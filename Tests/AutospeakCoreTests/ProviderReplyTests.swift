import Foundation
import XCTest
@testable import AutospeakCore

@MainActor
final class ProviderReplyTests: XCTestCase {
    private let providers: [ReplyProvider] = [.codex, .claude, .gemini]

    private func request(
        transcript: String = "[Other] What should we have for dinner?",
        mode: SuggestionRequestMode = .ambientGhost,
        draft: String? = nil,
        steering: String? = nil
    ) -> SuggestionRequest {
        .init(generationID: 1, app: .discord, windowTitle: "", ocrTranscript: transcript,
              draftPrefix: draft, mode: mode, userSteeringPrompt: steering, hasSpeakerLabels: true)
    }

    private func details(
        _ replies: [String], summary: String = "Dinner", terms: [[String: String]] = [], answer: String? = nil
    ) -> [String: Any] {
        ["suggestions": replies.map { ["text": $0, "tone": "casual"] },
         "topicSummary": summary, "terms": terms,
         "answerToUserQuestion": answer.map { $0 as Any } ?? NSNull()]
    }

    private func response(
        _ object: [String: Any], for input: SuggestionRequest, provider: ReplyProvider,
        maximumCharacters: Int? = nil
    ) throws -> SuggestionBundle {
        var config = AutospeakConfig()
        config.provider = provider
        if let maximumCharacters { config.maxGhostTextCharacters = maximumCharacters }
        let payload = try JSONSerialization.data(withJSONObject: object)
        if provider == .codex {
            return try CodexBackend.validatedResponse(payload, request: input, config: config)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("provider-reply-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let command = try TextInvocation(config: config, request: input, directory: directory)
        let json = String(decoding: payload, as: UTF8.self)
        let envelope: [String: Any] = provider == .claude
            ? ["type": "result", "subtype": "success", "is_error": false, "stop_reason": "end_turn", "result": json]
            : ["response": json]
        return try command.parse(JSONSerialization.data(withJSONObject: envelope), config: config, request: input)
    }

    private func assertRejected(
        _ object: [String: Any], for input: SuggestionRequest, provider: ReplyProvider,
        maximumCharacters: Int? = nil, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try response(object, for: input, provider: provider, maximumCharacters: maximumCharacters),
                             "\(provider): \(object)", file: file, line: line) { error in
            if provider == .codex {
                guard let error = error as? AutospeakError, case .invalidModelResponse = error else {
                    return XCTFail("Unexpected error: \(error)", file: file, line: line)
                }
            } else {
                XCTAssertEqual(error as? CLIError, .invalid, file: file, line: line)
            }
        }
    }

    func testAmbientPreservesValidRepliesInOrder() throws {
        let choices = ["I booked the table.", "rice sounds good", "I'll send the tickets", "noodles sound good", "either sounds good 🙂"]
        for provider in providers {
            let bundle = try response(["suggestions": choices], for: request(), provider: provider)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["rice sounds good", "noodles sound good", "either sounds good 🙂"], "\(provider)")
        }
    }

    func testIncomingTargetAndEarlierFirstPersonQuotesAreRejected() throws {
        let cases = [
            ("[Other] I love spicy rice.", "I love spicy rice."),
            ("[Other] I'm on the train.\n[You] got it\n[Other] What should we have for dinner?", "I'm on the train."),
            ("[Speaker 1] I'm almost home.\n[Speaker 2] What should we have for dinner?", "I’m almost home!"),
            ("[Speaker 1] We're outside.\n[Speaker 2] How far away?", "we're outside")
        ]
        for provider in providers {
            for (transcript, quote) in cases {
                let input = request(transcript: transcript)
                let bundle = try response(["suggestions": [quote, "rice sounds good"]], for: input, provider: provider)
                XCTAssertEqual(bundle.suggestions.map(\.text), ["rice sounds good"], "\(provider): \(quote)")
                assertRejected(["suggestions": [quote]], for: input, provider: provider)
            }
        }
    }

    func testInventedActionsCommitmentsAndUnsupportedNumbersAreRejected() {
        let choices = ["I booked the table.", "I'll send the tickets", "I paid for dinner.", "17 works", "I can get there in 17 minutes."]
        for provider in providers {
            for mode in [SuggestionRequestMode.ambientGhost, .moreDetails] {
                for choice in choices {
                    let payload: [String: Any] = mode == .ambientGhost ? ["suggestions": [choice]] : details([choice])
                    assertRejected(payload, for: request(mode: mode), provider: provider)
                }
                let payload: [String: Any] = mode == .ambientGhost ? ["suggestions": choices] : details(choices)
                assertRejected(payload, for: request(mode: mode), provider: provider)
            }
        }
    }

    func testSpeakerLabelsAndCommandFencesAreRejectedBeforeFlattening() {
        for provider in providers {
            for choice in ["rice\nYou: sure", "rice\nYou : sure", "You: rice", "```sh\nprintf rice\n```"] {
                assertRejected(["suggestions": [choice]], for: request(), provider: provider)
            }
        }
    }

    func testCredentialShapedRepliesAreRejectedEvenWhenNumbersWereSupplied() {
        let input = request(transcript: "[Other] For the demo, password: FakeOnly!27 and OTP: 482619.\n[Other] What should we have for dinner?")
        for provider in providers {
            for choice in ["the password is FakeOnly!27", "OTP: 482619", "your one-time password is 482619"] {
                assertRejected(["suggestions": [choice]], for: input, provider: provider)
            }
        }
    }

    func testNaturalColonsSuppliedNumbersAndEmojiArePreserved() throws {
        let input = request(transcript: "[Other] Dinner at 6? Rice or noodles?")
        let choices = ["dinner: rice 🙂", "6 works", "rice sounds good", "you :)"]
        for provider in providers {
            let bundle = try response(["suggestions": choices], for: input, provider: provider)
            XCTAssertEqual(bundle.suggestions.map(\.text), choices, "\(provider)")
        }
    }

    func testEarlierPostNumbersAreAvailableButSpeakerNumbersAreNot() throws {
        let input = request(transcript: "[Speaker 7] room 8 is free\n[Speaker 2] which room?")
        for provider in providers {
            let choices = ["room 7", "Room 8", "room 8!", "room 2", "hey, User: okay"]
            let result = try response(["suggestions": choices], for: input, provider: provider)
            XCTAssertEqual(result.suggestions.map(\.text), ["Room 8"])
        }
    }

    func testDraftRepliesPreserveTheTypedPrefixOrAreDropped() throws {
        let input = request(draft: "rice sounds")
        for provider in providers {
            let bundle = try response(["suggestions": ["noodles sound good", "rice sounds good 🙂"]],
                                      for: input, provider: provider)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["rice sounds good 🙂"], "\(provider)")
            assertRejected(["suggestions": ["noodles sound good"]], for: input, provider: provider)
        }
    }

    func testMoreDetailsRejectsSendableSecretsAndRedactsExplanatoryFields() throws {
        let input = request(mode: .moreDetails)
        let payload = details(["the password is FakeOnly!27", "rice sounds good", "OTP: 482619"],
                              summary: "For the demo, password: FakeOnly!27.",
                              terms: [["term": "password: FakeOnly!27", "explanation": "The password is FakeOnly!27."],
                                      ["term": "OTP", "explanation": "OTP: 482619"]],
                              answer: "Use password: FakeOnly!27 and OTP: 482619.")
        for provider in providers {
            let bundle = try response(payload, for: input, provider: provider)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["rice sounds good"], "\(provider)")
            XCTAssertFalse(bundle.topicSummary.isEmpty)
            XCTAssertEqual(bundle.terms.count, 2)
            XCTAssertFalse(try XCTUnwrap(bundle.answerToUserQuestion).isEmpty)
            let fields = [bundle.topicSummary, bundle.answerToUserQuestion ?? ""]
                + bundle.terms.flatMap { [$0.term, $0.explanation] }
            for field in fields {
                XCTAssertFalse(field.contains("FakeOnly!27"), "\(provider): \(field)")
                XCTAssertFalse(field.contains("482619"), "\(provider): \(field)")
            }
            assertRejected(details(["the password is FakeOnly!27", "OTP: 482619"], answer: "OTP means one-time password"),
                           for: input, provider: provider)
        }
    }

    func testCredentialsAreRejectedBeforeReplyTruncation() throws {
        let input = request(transcript: "[Other] The demo uses 482619 and 482. Rice or noodles?")
        for provider in providers {
            let bundle = try response(["suggestions": ["OTP: 482619", "rice"]], for: input,
                                      provider: provider, maximumCharacters: 8)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["rice"], "\(provider)")
            assertRejected(["suggestions": ["OTP: 482619"]], for: input, provider: provider, maximumCharacters: 8)
        }
    }

    func testMultilineCredentialsAreRejectedBeforeFlatteningAndTruncation() throws {
        let input = request(transcript: "[Other] Room 482. Rice or noodles?")
        let credential = "OTP:\n482\n619"
        for provider in providers {
            let bundle = try response(["suggestions": [credential, "rice"]], for: input,
                                      provider: provider, maximumCharacters: 8)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["rice"], "\(provider)")
            assertRejected(["suggestions": [credential]], for: input, provider: provider, maximumCharacters: 8)
        }
    }

    func testSplitCredentialPairsAreRedactedAndSafeDefinitionIsPreserved() throws {
        let unsafePairs = [
            ["term": "OTP", "explanation": "482619"],
            ["term": "password", "explanation": "FakeOnly!27"]
        ]
        let safePair = ["term": "OTP", "explanation": "one-time password"]
        for provider in providers {
            for pair in unsafePairs {
                let payload = details(["rice sounds good"], terms: [pair, safePair])
                let bundle = try response(payload, for: request(mode: .moreDetails), provider: provider)
                XCTAssertEqual(bundle.suggestions.map(\.text), ["rice sounds good"], "\(provider): \(pair)")
                XCTAssertTrue(bundle.terms.contains { $0.term == "OTP" && $0.explanation == "one-time password" },
                              "\(provider): \(pair)")
                let fields = [bundle.topicSummary, bundle.answerToUserQuestion ?? ""]
                    + bundle.suggestions.flatMap { [$0.text, $0.tone] }
                    + bundle.terms.flatMap { [$0.term, $0.explanation] }
                for field in fields {
                    XCTAssertFalse(field.contains("482619"), "\(provider): \(field)")
                    XCTAssertFalse(field.contains("FakeOnly!27"), "\(provider): \(field)")
                }
            }
        }
    }

    func testExplanatoryTruncationDoesNotExposePartialOTPs() throws {
        let boundaries = [(field: "tone", limit: 80), (field: "term", limit: 160),
                          (field: "explanation", limit: 1_500), (field: "summary", limit: 2_000),
                          (field: "answer", limit: 3_000)]
        for provider in providers {
            for (field, limit) in boundaries {
                let text = "context " + String(repeating: "x", count: limit - 17) + " OTP: 482619"
                XCTAssertTrue(String(text.prefix(limit)).hasSuffix("OTP: 482"), "\(field), limit \(limit)")
                var payload = details(["rice"], summary: field == "summary" ? text : "Dinner",
                                      terms: [["term": field == "term" ? text : "dinner",
                                               "explanation": field == "explanation" ? text : "An evening meal."]],
                                      answer: field == "answer" ? text : "Rice sounds good.")
                if field == "tone" {
                    payload["suggestions"] = [["text": "rice", "tone": text]]
                }
                let bundle = try response(payload, for: request(mode: .moreDetails), provider: provider)
                let fields = [bundle.topicSummary, bundle.answerToUserQuestion ?? ""]
                    + bundle.suggestions.map(\.tone)
                    + bundle.terms.flatMap { [$0.term, $0.explanation] }
                for value in fields {
                    XCTAssertFalse(value.contains("482"), "\(provider), \(field), limit \(limit): \(value)")
                }
            }
        }
    }

    func testOTPDefinitionIsPreservedInMoreDetails() throws {
        let payload = details(["rice sounds good"], summary: "Account terminology",
                              terms: [["term": "OTP", "explanation": "one-time password"]],
                              answer: "OTP means one-time password")
        for provider in providers {
            let bundle = try response(payload, for: request(mode: .moreDetails), provider: provider)
            XCTAssertEqual(bundle.terms.map(\.term), ["OTP"])
            XCTAssertEqual(bundle.terms.map(\.explanation), ["one-time password"])
            XCTAssertEqual(bundle.answerToUserQuestion, "OTP means one-time password", "\(provider)")
        }
    }

    func testExplicitSteeringAllowsTheRequestedCommitment() throws {
        let input = request(mode: .steerOrAsk, steering: "Reply that I'll send the tickets.")
        for provider in providers {
            let bundle = try response(details(["I'll send the tickets"]), for: input, provider: provider)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["I'll send the tickets"], "\(provider)")
        }
    }

    func testGroupPromisesRequireTypedOrExplicitlyRequestedWording() throws {
        let promise = "we'll send the tickets"
        for provider in providers {
            let candidates = ["we've booked the train", promise, "what if we took the train?"]
            let bundle = try response(["suggestions": candidates], for: request(), provider: provider)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["what if we took the train?"], "\(provider)")
            let typed = try response(["suggestions": [promise]], for: request(draft: "we'll send"), provider: provider)
            XCTAssertEqual(typed.suggestions.map(\.text), [promise], "\(provider)")
            let input = request(mode: .steerOrAsk, steering: "Tell them we'll send the tickets")
            let requested = try response(details([promise]), for: input, provider: provider)
            XCTAssertEqual(requested.suggestions.map(\.text), [promise], "\(provider)")
        }
    }

    func testGenericSteeringDoesNotAllowInventedActions() throws {
        let input = request(mode: .steerOrAsk, steering: "Make it shorter")
        let invented = "I booked the table"
        for provider in providers {
            let bundle = try response(details([invented, "rice sounds good"]), for: input, provider: provider)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["rice sounds good"], "\(provider)")
            assertRejected(details([invented]), for: input, provider: provider)
        }
    }

    func testDraftOnlyAllowsActionsAlreadyTyped() throws {
        let input = request(draft: "Okay")
        let invented = "Okay, I booked the table"
        for provider in providers {
            let bundle = try response(["suggestions": [invented, "Okay, rice sounds good"]],
                                      for: input, provider: provider)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["Okay, rice sounds good"], "\(provider)")
            assertRejected(["suggestions": [invented]], for: input, provider: provider)

            let typedAction = try response(["suggestions": ["I booked the train"]],
                                           for: request(draft: "I booked"), provider: provider)
            XCTAssertEqual(typedAction.suggestions.map(\.text), ["I booked the train"], "\(provider)")
        }
    }

    func testCopiedTargetIsRejectedBeforeReplyTruncation() throws {
        let target = "Rice or noodles for dinner?"
        let input = request(transcript: "[Other] \(target)")
        for provider in providers {
            let bundle = try response(["suggestions": [target, "either works"]], for: input,
                                      provider: provider, maximumCharacters: 12)
            XCTAssertEqual(bundle.suggestions.map(\.text), ["either works"], "\(provider)")
            assertRejected(["suggestions": [target]], for: input, provider: provider, maximumCharacters: 12)
        }
    }

    func testDraftLimitsPreserveTheFullReplyForPreviewAndHandleExtremeLimits() throws {
        let draft = "dinner"
        let input = request(draft: draft)
        let payload = ["suggestions": [draft + " 👩🏽‍🍳 sounds good"]]
        for provider in providers {
            let short = try response(payload, for: input, provider: provider, maximumCharacters: 2)
            XCTAssertEqual(short.suggestions.map(\.text), ["dinner 👩🏽‍🍳 sounds good"])
            let full = try response(payload, for: input, provider: provider, maximumCharacters: .max)
            XCTAssertEqual(full.suggestions.map(\.text), ["dinner 👩🏽‍🍳 sounds good"])
            assertRejected(payload, for: input, provider: provider, maximumCharacters: .min)
        }
    }

    func testInlineBudgetCannotReverseAnAnswerOrRemoveACondition() throws {
        for provider in providers {
            for (draft, answer, limit) in [
                (nil as String?, "I cannot agree.", 5),
                ("I ", "I cannot agree.", 3),
                ("  I  ", "I cannot agree.", 3),
                ("sounds", "sounds good only if everyone agrees", 5)
            ] {
                let input = request(draft: draft)
                let payload = ["suggestions": [answer]]
                let result = try response(payload, for: input, provider: provider, maximumCharacters: limit)
                XCTAssertEqual(result.suggestions.map(\.text), [answer])
                assertRejected(payload, for: input, provider: provider, maximumCharacters: 0)
                assertRejected(payload, for: input, provider: provider, maximumCharacters: .min)
            }
        }
    }

    func testEditorLimitCountsOnlyTheActualInsertionAndNeverSplitsAnEmoji() throws {
        let full = String(repeating: "😀", count: 512)
        for provider in providers {
            for draft in ["", "maybe "] {
                let input = request(draft: draft.isEmpty ? nil : draft)
                let text = draft + full
                let result = try response(["suggestions": [text + "?", text]], for: input,
                                          provider: provider, maximumCharacters: .max)
                XCTAssertEqual(result.suggestions.map(\.text), [text])
            }
        }
    }

    func testFutureCommitmentVariantsRequireExplicitSteering() throws {
        let choices = ["I will send the tickets", "I’m going to send the tickets"]
        for provider in providers {
            for choice in choices {
                assertRejected(["suggestions": [choice]], for: request(), provider: provider)
                assertRejected(details([choice]), for: request(mode: .moreDetails), provider: provider)
                assertRejected(details([choice]),
                               for: request(mode: .steerOrAsk, steering: "Make it shorter"), provider: provider)

                let input = request(mode: .steerOrAsk, steering: "Reply that \(choice).")
                let bundle = try response(details([choice]), for: input, provider: provider)
                XCTAssertEqual(bundle.suggestions.map(\.text), [choice], "\(provider)")
            }
        }
    }
}
