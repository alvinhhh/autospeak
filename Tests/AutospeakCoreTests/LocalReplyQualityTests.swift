import XCTest
@testable import AutospeakCore

final class LocalReplyQualityTests: XCTestCase {
    private func turn(_ transcript: String, draft: String? = nil, voice: PersonalVoice? = nil) throws -> LocalReply {
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
                                        ocrTranscript: transcript, draftPrefix: draft, mode: .ambientGhost,
                                        voice: voice, hasSpeakerLabels: true)
        return try XCTUnwrap(LocalReply(request, config: config))
    }

    func testDoesNotSpeakForAnotherParticipantOrRepeatTheQuestion() throws {
        let reply = try turn("""
            [Speaker 2] I left my bag on the train.
            [Speaker 1] oh no
            [Speaker 2] where should I look first?
            """)
        let options = reply.bundle(from: ["i left my bag on the train!", "Where should I look first", "try lost and found"])
        XCTAssertEqual(options.suggestions.map(\.text), ["try lost and found"])
        XCTAssertEqual(reply.bundle(from: ["oh no", "which train?", "what color was the bag?"]).suggestions.map(\.text),
                       ["oh no", "which train?", "what color was the bag?"])
    }

    func testRejectsDialogueLabelsButKeepsNaturalColonsAndEmoji() throws {
        let reply = try turn("[Other] what should we get for 2 people?")
        for text in ["Me: noodles", "[You] dumplings", "soup? Friend: yep", "rice\nYou: sure",
                     "Speaker 2: pizza", "hey, User: salad", "pasta [Me] sure"] {
            XCTAssertTrue(reply.bundle(from: [text]).suggestions.isEmpty, text)
        }
        let good = ["my vote: tacos 🌮", "you :)", "我选：饺子"]
        XCTAssertEqual(reply.bundle(from: good).suggestions.map(\.text), good)
    }

    func testCompletedActionsDoNotComeFromTheModel() throws {
        let reply = try turn("[Other] any news about the trip?")
        for text in ["I booked the train", "yeah, I’ve paid for it", "hey, I sent the tickets", "i just bought them"] {
            XCTAssertTrue(reply.bundle(from: [text]).suggestions.isEmpty, text)
        }
        let good = ["should we book now?", "who paid for it?", "¿vamos en tren?"]
        XCTAssertEqual(reply.bundle(from: good).suggestions.map(\.text), good)
        let draft = try turn("[Other] any news about the trip?", draft: "I booked")
        XCTAssertEqual(draft.bundle(from: ["I booked the train", "I booked it. You: nice"]).suggestions.map(\.text),
                       ["I booked the train"])
    }

    func testCheckForCopiesAgainAfterVoiceAbbreviations() throws {
        let voice = PersonalVoice(turns: [.init(text: "see u later", author: .me), .init(text: "thank u", author: .me)])
        let reply = try turn("[Other] when should we meet u?", voice: voice)
        let options = reply.bundle(from: ["when should we meet you?", "after you finish", "after u finish"])
        XCTAssertEqual(options.suggestions.map(\.text), ["after u finish"])
    }
}
