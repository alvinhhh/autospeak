import XCTest
@testable import AutospeakCore

final class InstantSuggestionsTests: XCTestCase {
    func testRecognizedThanksKeepTheWritersUsualResponse() {
        for expression in ["you're welcome", "anytime"] {
            let own = ChatMessage(expression, author: .me)
            XCTAssertEqual(answer([own, own, .init("thank you", author: .other)]).first, expression)
        }
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func context(_ turns: [ChatMessage], settings: ConversationPreferences = .init()) -> ConversationHistory {
        var history = ConversationHistory()
        _ = history.read(.init(transcript: "", page: .init(messages: turns)), identity: "active", now: now, settings: settings)
        return history
    }

    private func answer(_ rows: [ChatMessage], draft: String? = nil, config: AutospeakConfig = .init()) -> [String] {
        let history = context(rows, settings: config.conversation)
        return InstantSuggestions.suggest(in: history, draft: draft, config: config)?.suggestions.map(\.text) ?? []
    }

    func testOnlyVerifiedIncomingGIFsWithEnglishContextUseLocalMediaReplies() {
        let earlier = ChatMessage("i finished the last level", author: .other)
        let mine = ChatMessage("i have two tickets for tomorrow", author: .me)
        let gif = ChatMessage("", author: .other, id: "post", media: .gif)
        let rows = [earlier, mine, gif]
        let suggestions = answer(rows)
        XCTAssertTrue(answer(rows + [mine]).isEmpty)
        XCTAssertEqual(suggestions.count, 3)
        XCTAssertTrue(suggestions[0].contains("gif"))
        XCTAssertEqual(suggestions, answer([earlier, gif]))
        XCTAssertTrue(answer([earlier, .init(gif.text, author: .other)]).isEmpty)
        XCTAssertTrue(answer([earlier, .init("", author: .other, media: .image)]).isEmpty)
        XCTAssertTrue(answer([earlier, .init("", author: .me, media: .gif)]).isEmpty)
        XCTAssertTrue(answer([mine, gif]).isEmpty)
        XCTAssertTrue(answer([.init("Qué buena noticia", author: .other), mine, gif]).isEmpty)
        var config = AutospeakConfig()
        config.conversation.instantSuggestions = false
        XCTAssertTrue(answer(rows, config: config).isEmpty)
        config.conversation.instantSuggestions = true
        config.personaStyle = .custom
        XCTAssertTrue(answer(rows, config: config).isEmpty)
    }

    func testMediaAndTypedLabelsCannotShareCachedSuggestions() {
        var history = ConversationHistory()
        let gif = ChatMessage("", author: .other, id: "same", media: .gif)
        let typed = ChatMessage(gif.text, author: .other, id: "same")
        func ingest(_ post: ChatMessage) -> String {
            _ = history.read(.init(transcript: "", page: .init(messages: [post])),
                             identity: "active", now: now, settings: .init())
            return history.textFingerprint
        }
        let original = ingest(gif)
        XCTAssertEqual(history.turns.last?.media, .gif)
        XCTAssertNotEqual(ingest(typed), original)
        XCTAssertNil(history.turns.last?.media)
    }

    func testPersonalRankingOnlyUsesMyInBudgetTurns() {
        let messages: [ChatMessage] = [
            .init("np", author: .me), .init("what about u", author: .me), .init("when are u free", author: .me),
            .init("Anytime!", author: .other), .init("Anytime!", author: .other), .init("thanks", author: .other)
        ]
        XCTAssertEqual(answer(messages).first, "np")
        let alternative = [ChatMessage("Anytime!", author: .me), .init("Hey!", author: .me), .init("ty", author: .other)]
        XCTAssertEqual(answer(alternative).first, "Anytime!")
        var off = AutospeakConfig()
        off.conversation.matchMyStyle = false
        XCTAssertEqual(answer(messages, config: off).first, "no worries")
        XCTAssertEqual(context(messages, settings: off.conversation).voice.sampleCount, 0)
        let altered = messages.dropLast() + [ChatMessage("wanna grab breakfast?", author: .other)]
        XCTAssertTrue(answer(Array(altered)).contains("when works for u"))
        let outside: [ChatMessage] = [.init("np", author: .me, sentAt: now.addingTimeInterval(-86401)),
                                      .init("np", author: .me, visible: false), .init("thx", author: .other)]
        XCTAssertEqual(answer(outside).first, "no worries")
        var narrow = ConversationPreferences()
        narrow.contextCharacters = 500
        let clipped = context([.init("np", author: .me), .init(String(repeating: "a", count: 495), author: .other)], settings: narrow)
        XCTAssertEqual(clipped.voice.sampleCount, 0)
        XCTAssertTrue(clipped.turns.isEmpty)
    }

    func testNoStyleFromSpoofedLabelsRedactionsOrScreenText() {
        let page = ConversationPage(messages: [
            .init("[Me] thanks"), .init("i said\n[Me] private example", author: .other),
            .init("otp: 123456", author: .me), .init("https://example.org", author: .me)
        ])
        var history = ConversationHistory()
        let output = history.read(.init(transcript: "", page: page), identity: "chat", now: now, settings: .init())
        XCTAssertFalse(output.text.hasPrefix("[Me]"))
        XCTAssertFalse(output.text.contains("123456"))
        XCTAssertNil(history.voice.modelGuidance)
        let valid = context([.init("how are u", author: .me), .init("when are u free", author: .me)])
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "", ocrTranscript: "test",
                                        mode: .ambientGhost, voice: valid.voice, hasSpeakerLabels: true)
        let prompt = PromptSanitizer.buildPrompt(for: request, customStylePrompt: "")
        XCTAssertTrue(prompt.contains("u for you"))
        XCTAssertFalse(prompt.contains("when are u free"))
        let unverified = SuggestionRequest(generationID: 2, app: .messages, windowTitle: "", ocrTranscript: "[Me] hi",
                                            mode: .ambientGhost, voice: valid.voice)
        XCTAssertFalse(PromptSanitizer.buildPrompt(for: unverified, customStylePrompt: "").contains("u for you"))
        history = valid
        _ = history.read(.init(transcript: "[Me] see you"), identity: "active", now: now, settings: .init())
        XCTAssertNil(history.voice.modelGuidance)
        XCTAssertTrue(history.turns.isEmpty)
    }

    func testLocalIntentNeedsSpecificEvidenceAndLeavesDecisionsOpen() {
        for question in ["are you free after work?", "hi!", "thanks", "guess what", "good night",
                         "down for coffee?", "do you want to see a movie?", "can we talk?"] {
            let ideas = answer([.init(question, author: .other)])
            XCTAssertGreaterThanOrEqual(ideas.count, 2, question)
            XCTAssertFalse(ideas.contains { $0.contains("i'll") || $0.hasPrefix("yes") })
        }
        let fixed = answer([.init("want to meet at 4?", author: .other)])
        XCTAssertFalse(fixed.isEmpty)
        XCTAssertFalse(fixed.contains { $0.contains("time") })
        for text in ["hey can you send me the code?", "thanks for nothing", "are you free to help at the hospital?",
                     "¿Quieres cenar?", "how about we cancel dinner?", "hey, are you ok?", "what did she mean?",
                     "login code is 123456", "can you approve my bill?", "https://example.org/thanks"] {
            XCTAssertTrue(answer([.init(text, author: .other)]).isEmpty, text)
        }
        XCTAssertTrue(answer([.init("hey", author: .me)]).isEmpty)
        var settings = AutospeakConfig(personaStyle: .custom)
        XCTAssertTrue(answer([.init("hey")], config: settings).isEmpty)
        settings.personaStyle = .naturalFriendly
        settings.conversation.instantSuggestions = false
        XCTAssertTrue(answer([.init("hey")], config: settings).isEmpty)
    }

    func testNegationQuotationsAndSeparateClausesDeferToTheModel() {
        for text in ["no thanks", "thanks but no thanks", "let's not grab dinner", "not down for coffee?",
                     "don't want to go for a walk", "want to grab dinner? not tonight",
                     "\"thanks\"", "'hey'", "“i got the job”", "‘can we talk?’", "let's grab 'coffee'?", "> thanks", "`hi`",
                     "coffee? lunch?", "want to grab dinner. go for a walk?", "coffee, tea?",
                     "want to grab coffee; go for a walk?", "thanks 🙄", "coffee? 🚫"] {
            XCTAssertTrue(answer([.init(text, author: .other)]).isEmpty, text)
        }
    }

    func testQuestionsAndAmbiguousUpdatesDoNotEstablishGratitudeOrGoodNews() {
        for text in ["thanks?", "good night?", "morning?", "i passed?", "we won?!", "i got the job?",
                     "i passed", "i got in"] {
            XCTAssertTrue(answer([.init(text, author: .other)]).isEmpty, text)
        }
        for text in ["thanks!", "good night!", "we won!", "i got the job 🎉"] {
            XCTAssertFalse(answer([.init(text, author: .other)]).isEmpty, text)
        }
    }

    func testInvitationTimeBoundsStillLeaveTheMeetingTimeOpen() {
        for text in ["want to grab coffee after 5?", "lunch before 2?", "dinner by 8 pm?",
                     "coffee after 4:30?", "lunch before noon?", "coffee after work?",
                     "want to grab dinner tomorrow?", "coffee tonight?"] {
            let ideas = answer([.init(text, author: .other)])
            XCTAssertEqual(ideas.first, "what time were you thinking?", text)
        }
        var concise = AutospeakConfig(personaStyle: .conciseDirect)
        concise.conversation.continueWhileTyping = true
        let incoming = ChatMessage("coffee after 5?", author: .other)
        XCTAssertEqual(answer([incoming], config: concise).first, "what time?")
        XCTAssertEqual(answer([incoming], draft: "Can we do", config: concise).first,
                       "Can we do a little later?")
    }

    func testValidatedClocksKeepFixedTimeInvitationReplies() {
        for text in ["want to meet at 4?", "want to meet around 5?", "coffee at 4:30?",
                     "lunch at 12 pm?", "dinner 5pm?", "coffee 17:30?", "coffee at noon?",
                     "want to meet at midnight?", "let’s grab coffee at 5pm", "coffee now?", "lunch rn?"] {
            let ideas = answer([.init(text, author: .other)])
            XCTAssertEqual(ideas.first, "where were you thinking?", text)
            XCTAssertFalse(ideas.contains { $0.contains("time") }, text)
        }
    }

    func testHeadcountsAmbiguousNumbersAndInvalidClocksDeferToTheModel() {
        for text in ["dinner for 2?", "coffee 5?", "want to meet at 99?", "lunch at 12:75?",
                     "coffee at 0pm?", "coffee at 13 pm?", "coffee at 5pm am?", "coffee pm?",
                     "coffee at 5 and 6?", "coffee at 5:3?", "coffee at 5:30:20?", "coffee now at 5?"] {
            XCTAssertTrue(answer([.init(text, author: .other)]).isEmpty, text)
        }
    }

    func testPlainGreetingsAndCommonInvitationFormsStayLocal() {
        for text in ["hi!", "hi,", "HELLO!!!", "hey 👋", "hey :)", "hello :-)", "heya", "hello there", "hey hey",
                     "are u free?", "u busy?", "are you free now?", "are u free rn?",
                     "can we grab coffee?", "could we go for a walk?", "do u want to grab lunch?", "coffee?  "] {
            XCTAssertGreaterThanOrEqual(answer([.init(text, author: .other)]).count, 2, text)
        }
    }

    func testMixedLanguageMessagesDeferAndGenericDraftCompletionsStillWork() {
        for text in ["hey 你好", "thanks gracias", "want to grab café?", "coffee mañana?", "hi でも忙しい"] {
            XCTAssertTrue(answer([.init(text, author: .other)]).isEmpty, text)
        }
        let gif = ChatMessage("", author: .other, media: .gif)
        for text in ["what buena noticia", "you sabes que", "what 你好", "the fiesta is mañana"] {
            XCTAssertTrue(answer([.init(text, author: .other), gif]).isEmpty, text)
        }
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        for text in ["no thanks", "\"coffee?\"", "thanks gracias"] {
            let incoming = ChatMessage(text, author: .other)
            XCTAssertEqual(answer([incoming], draft: "Let me know", config: config).first,
                           "Let me know what you think", text)
            XCTAssertTrue(answer([incoming], draft: "Can we do", config: config).isEmpty, text)
        }
    }

    func testInstantRepliesWaitForAnotherPersonAfterAnOutgoingTurn() {
        let thanks = ChatMessage("thanks", author: .other)
        for matching in [false, true] {
            var config = AutospeakConfig()
            config.conversation.matchMyStyle = matching
            let reply = answer([thanks, .init("good morning", author: .me),
                                .init("hey", author: .unknown)], config: config)
            XCTAssertTrue(reply.isEmpty)
            XCTAssertFalse(answer([thanks, .init("bye", author: .me), thanks], config: config).isEmpty)
            XCTAssertTrue(answer([.init("thanks", author: .me)], config: config).isEmpty)
            XCTAssertTrue(answer([.init("thanks", author: .unknown)], config: config).isEmpty)
            config.conversation.continueWhileTyping = true
            XCTAssertEqual(answer([.init("thanks", author: .me)], draft: "I was wond", config: config).first,
                           "I was wondering if")
        }
    }

    func testFamiliarEndingsRequireRepeatedSafePersonalExamples() {
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        let row = ChatMessage("where do we go?", author: .me)
        let other = ChatMessage("where do we go?", author: .other)
        let recent = ChatMessage("we have a few ideas", author: .other)
        let draft = "Where do"
        XCTAssertEqual(answer([row, row, recent], draft: draft, config: config).first, "Where do we go?")
        XCTAssertTrue(answer([row, other, recent], draft: draft, config: config).isEmpty)
        XCTAssertEqual(answer([row, row, recent], draft: "OK, where do we", config: config).first, "OK, where do we go?")
        XCTAssertEqual(answer([recent], draft: "Not tonight but when are yo", config: config).first, "Not tonight but when are you free?")
        XCTAssertEqual(answer([recent], draft: "I saw it! How did", config: config).first, "I saw it! How did it go?")
        XCTAssertEqual(answer([recent], draft: "Maybe, let me kn", config: config).first, "Maybe, let me know what you think")
        XCTAssertTrue(answer([recent], draft: "Maybe, let me kn ", config: config).isEmpty)
        let privateRow = ChatMessage("where do Sam and Mia go?", author: .me)
        XCTAssertTrue(answer([privateRow, privateRow, recent], draft: draft, config: config).isEmpty)
        config.conversation.matchMyStyle = false
        XCTAssertTrue(answer([row, row, recent], draft: draft, config: config).isEmpty)
        XCTAssertEqual(answer([recent], draft: "Let me know", config: config).first, "Let me know what you think")
        config.conversation.continueWhileTyping = false
        XCTAssertTrue(answer([recent], draft: "Let me know", config: config).isEmpty)
    }

    func testFamiliarEndingsDoNotInventAvailabilityFromEarlierMessages() {
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        let incoming = ChatMessage("want to grab dinner tomorrow?", author: .other)
        for phrase in ["i think i can be there", "i think i could be there", "i think i can go later"] {
            let row = ChatMessage(phrase, author: .me)
            let history = context([row, row, incoming], settings: config.conversation)
            XCTAssertEqual(history.familiarPhrases, [phrase])
            for draft in ["I think", "I think ", "I think I c", "OK, I think", String(phrase.dropLast(7))] {
                XCTAssertNil(InstantSuggestions.suggest(in: history, draft: draft, config: config),
                             "\(phrase), draft: \(draft)")
            }
        }
    }

    func testHistoricalAgreementDoesNotDecideANewInvitation() {
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        let invitation = ChatMessage("want to grab dinner tomorrow?", author: .other)
        for phrase in ["i think that sounds good", "i think that works for me", "i think we can go",
                       "i think i like it", "i think that is good!", "i think we are free"] {
            let mine = ChatMessage(phrase, author: .me)
            let rows = [mine, mine, invitation]
            XCTAssertEqual(context(rows, settings: config.conversation).familiarPhrases, [phrase])
            for draft in ["I think", "I think ", "Well, I think", "I think that"] {
                XCTAssertEqual(answer(rows, draft: draft, config: config),
                               answer([invitation], draft: draft, config: config), "\(phrase) after \(draft)")
            }
        }
    }

    func testFamiliarQuestionDoesNotBringAlongAnOldAnswer() {
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        let incoming = ChatMessage("we have a few ideas", author: .other)
        for phrase in ["where do we go? i like it?", "where do we go? i like it"] {
            let mine = ChatMessage(phrase, author: .me)
            let replies = answer([mine, mine, incoming], draft: "Where do we", config: config)
            XCTAssertEqual(replies, ["Where do we go?"], phrase)
        }
        for phrase in ["where do we go and i go", "where do we go.example", "where do we go? [REDACTED]"] {
            let joined = ChatMessage(phrase, author: .me)
            XCTAssertTrue(answer([joined, joined, incoming], draft: "Where do we", config: config).isEmpty, phrase)
        }
    }

    func testFamiliarEndingsPreserveHarmlessStyleAndClaimsAlreadyInTheDraft() {
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        let incoming = ChatMessage("want to grab dinner tomorrow?", author: .other)
        let cases = [
            ("i think that sounds good", "I think that sounds g", "I think that sounds good"),
            ("i think that works for me", "I think that works", "I think that works for me"),
            ("would that be good?", "Would that be", "Would that be good?"),
            ("were you free?", "Were you", "Were you free?"),
            ("was that the one?", "Was that", "Was that the one?"),
            ("i think i can be there later", "I think I can be there", "I think I can be there later"),
            ("where do we go?", "I can be there, where do", "I can be there, where do we go?"),
            ("where do we go?", "Not tonight but where do", "Not tonight but where do we go?"),
            ("what if i can be there", "What if", "What if i can be there")
        ]
        for (phrase, draft, expected) in cases {
            let row = ChatMessage(phrase, author: .me)
            XCTAssertEqual(answer([row, row, incoming], draft: draft, config: config), [expected], draft)
        }
    }

    func testRejectedFamiliarEndingsLeaveSafeAlternativesAndInstantRulesAvailable() {
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        let incoming = ChatMessage("want to grab dinner tomorrow?", author: .other)
        let claim = ChatMessage("let me know and i can go", author: .me)
        let safe = ChatMessage("let me know when you are free", author: .me)
        let matches = answer([claim, claim, safe, safe, incoming], draft: "Let me know", config: config)
        XCTAssertEqual(matches.first, "Let me know when you are free")
        XCTAssertFalse(matches.contains("Let me know and i can go"))

        let commitment = ChatMessage("let me know and i can be there", author: .me)
        let replies = answer([commitment, commitment, incoming], draft: "Let me know", config: config)
        XCTAssertEqual(replies, answer([incoming], draft: "Let me know", config: config))
        XCTAssertEqual(replies.first, "Let me know what you think")
    }

    func testEmojiBelongToSpecificExpressionsAndTypingKeepsCapitalization() {
        let own = ChatMessage("no worries 👍", author: .me)
        XCTAssertEqual(answer([own, own, .init("thanks", author: .other)]).first, "no worries 👍")
        XCTAssertFalse(answer([own, own, .init("goodnight", author: .other)]).joined().contains("👍"))
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        let proposals = answer([.init("what about the tickets?", author: .other)], draft: "I was wond", config: config)
        XCTAssertEqual(proposals.first, "I was wondering if")
        XCTAssertEqual(DraftCompletion.suffix(of: proposals.first ?? "", after: "I was wond"), "ering if")
    }

    func testUnchangedPageExpiresAndEditsRemainSignificant() {
        var history = ConversationHistory()
        var settings = ConversationPreferences()
        settings.historyMinutes = 1
        func read(_ text: String, _ speaker: ChatMessage.Author, _ clock: TimeInterval) -> String {
            let page = ConversationPage(messages: [.init(text, author: speaker, sentAt: now, id: "fixed")])
            return history.read(.init(transcript: "", page: page), identity: "key",
                                now: now.addingTimeInterval(clock), settings: settings).text
        }
        XCTAssertEqual(read("hello", .me, 0), "")
        XCTAssertEqual(history.voice.sampleCount, 1)
        let first = history.textFingerprint
        XCTAssertEqual(read("hello", .me, 5), "")
        XCTAssertEqual(first, history.textFingerprint)
        XCTAssertEqual(read("Hello", .me, 6), "")
        XCTAssertNotEqual(first, history.textFingerprint)
        XCTAssertEqual(read("Hello", .other, 10), "[Other] Hello")
        XCTAssertEqual(history.voice.sampleCount, 0)
        XCTAssertEqual(read("Hello", .other, 60), "[Other] Hello")
        XCTAssertEqual(read("Hello", .other, 61), "")
        XCTAssertEqual(read("Hello", .other, -65), "")
        XCTAssertEqual(read("Hello", .other, -60), "[Other] Hello")
    }
}
