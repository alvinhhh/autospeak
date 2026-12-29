import XCTest
@testable import AutospeakCore

final class LocalReplyQualityTests: XCTestCase {
    private func turn(_ transcript: String, draft: String? = nil, voice: PersonalVoice? = nil,
                      style: String? = nil) throws -> LocalReply {
        var config = AutospeakConfig()
        if let style {
            config.personaStyle = .custom
            config.customStylePrompt = style
        }
        config.conversation.continueWhileTyping = true
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
                                        ocrTranscript: transcript, draftPrefix: draft, mode: .ambientGhost,
                                        personaStyle: config.personaStyle, voice: voice, hasSpeakerLabels: true)
        return try XCTUnwrap(LocalReply(request, config: config))
    }

    func testThanksHistoryDoesNotPromoteAWelcomeAfterAnApology() throws {
        for expression in ["you're welcome", "anytime"] {
            let voice = PersonalVoice(turns: Array(repeating: .init(text: expression, author: .me), count: 2))
            let options = ["no worries", expression, "let's fix it"]
            for message in ["sorry about that", "no thanks", "thanks?", "thanks for nothing"] {
                let reply = try turn("[Other] " + message, voice: voice)
                XCTAssertEqual(reply.bundle(from: options).suggestions.map(\.text), options, message)
            }
            let thanks = try turn("[Other] thanks!", voice: voice)
            XCTAssertEqual(thanks.bundle(from: options).suggestions.map(\.text),
                           [expression, "no worries", "let's fix it"])
        }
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

    func testShortUpdatesDoNotChangeSpeakersButAcknowledgmentsRemainUseful() throws {
        for post in ["I’m almost home", "I'm outside", "we're here", "my car broke", "we left"] {
            let reply = try turn("[Speaker 2] \(post)\n[Speaker 1] where should we meet?")
            XCTAssertTrue(reply.bundle(from: [post + "!"]).suggestions.isEmpty, post)
        }
        for reaction in ["i agree", "i get it", "my bad", "i’m sorry", "well done", "were you there?",
                         "i don’t know", "i hope so", "i'm not sure"] {
            let reply = try turn("[Speaker 2] \(reaction)\n[Speaker 1] that's a shame")
            XCTAssertEqual(reply.bundle(from: [reaction]).suggestions.map(\.text), [reaction], reaction)
        }
    }

    func testCompletedActionsDoNotComeFromTheModel() throws {
        let reply = try turn("[Other] any news about the trip?")
        for text in ["I booked the train", "yeah, I’ve paid for it", "hey, I sent the tickets", "i just bought them",
                     "I booked it, right?", "maybe tacos, since I already reserved a table",
                     "do you know I sent the tickets?", "I took the train", "I’ve never been there",
                     "I thought we could try tacos, but I booked the train"] {
            XCTAssertTrue(reply.bundle(from: [text]).suggestions.isEmpty, text)
        }
        let good = ["should we book now?", "who paid for it?", "¿vamos en tren?"]
        XCTAssertEqual(reply.bundle(from: good).suggestions.map(\.text), good)
        let draft = try turn("[Other] any news about the trip?", draft: "I booked")
        XCTAssertEqual(draft.bundle(from: ["I booked the train", "I booked it. You: nice"]).suggestions.map(\.text),
                       ["I booked the train"])
    }

    func testRejectsUnsupportedPersonalExperiencePreferencesAndAvailability() throws {
        let reply = try turn("[Other] any ideas for tonight?")
        for text in ["I preferred the bridge", "the bridge was my favorite", "pottery is a favourite of mine",
                     "I loved that place", "I’d booked it earlier", "I liked the bridge more", "I prefer the bridge",
                     "I’m good for tomorrow", "what if instead I paid? I took the train yesterday",
                     "I’m around tonight", "tacos sound good, and I am available tonight",
                     "I can meet at noon", "I could come tonight, right?", "I am not free tonight",
                     "I’ll bring tacos", "I already know", "I’ve already decided", "let me grab the tickets",
                     "I can pick you up", "I can send the tickets"] {
            XCTAssertTrue(reply.bundle(from: [text]).suggestions.isEmpty, text)
        }
    }

    func testGroupCommitmentsMustComeFromTheWriter() throws {
        let reply = try turn("[Other] any news about the trip?")
        for text in ["we'll send the tickets", "We have just booked a train", "we’re coming too",
                     "we've paid already", "we will bring dinner", "we're going to reserve two seats",
                     "we can pick you up", "we're still busy", "it's our favorite place", "ive booked a train",
                     "we'll just send them", "we'll both be there", "i can go later"] {
            XCTAssertTrue(reply.bundle(from: [text]).suggestions.isEmpty, text)
        }
        for text in ["have we booked the train?", "what if we booked the train?", "we could try the train",
                     "should we meet tomorrow?", "we'll see", "we could meet there", "i could go for pizza",
                     "i can go with either", "any idea when we should leave?"] {
            XCTAssertEqual(reply.bundle(from: [text]).suggestions.map(\.text), [text], text)
        }
        let typed = try turn("[Other] any news about the trip?", draft: "we'll send")
        XCTAssertEqual(typed.bundle(from: ["we'll send the tickets", "we'll send them, we've paid"]).suggestions.map(\.text),
                       ["we'll send the tickets"])
    }

    func testKeepsChoicesAndHypotheticalQuestionsWithoutPersonalClaims() throws {
        let reply = try turn("[Other] any ideas for tonight?")
        for text in ["I’d try pottery", "I’d read a book", "my vote: tacos", "I thought we could try tacos",
                     "I was thinking we could try pottery", "I feel like tacos", "I need more details",
                     "I like that", "I love that", "I'm coming around to that idea",
                     "I just thought we could try tacos", "I had thought we could try pottery",
                     "what if I paid?", "what if I just booked it?", "if I took the train, would that work?",
                     "what if instead I booked a table?", "I’d prefer tacos", "I’m good for now",
                     "have I booked the right train?", "do I prefer tacos or soup?", "I could try pottery"] {
            XCTAssertEqual(reply.bundle(from: [text]).suggestions.map(\.text), [text.lowercased()], text)
        }
        XCTAssertTrue(reply.bundle(from: ["what if I paid? I booked the train already"]).suggestions.isEmpty)
    }

    func testACompletionMayExtendWhatIAlreadyWroteWithoutAddingAnotherClaim() throws {
        let typed = try turn("[Other] any news about the trip?", draft: "I booked")
        let result = typed.bundle(from: ["I booked the train", "I booked it, I will send the tickets",
                                         "I booked it. I’ve already paid"])
        XCTAssertEqual(result.suggestions.map(\.text), ["I booked the train"])
        let neutral = try turn("[Other] any news about the trip?", draft: "Okay")
        XCTAssertTrue(neutral.bundle(from: ["Okay, I will send the tickets", "Okay, I booked a train",
                                             "Okay, I’m going to send them"]).suggestions.isEmpty)
        let split = try turn("[Other] choose room 482 or room 619?", draft: "OTP: 482")
        XCTAssertTrue(split.bundle(from: ["OTP: 482 619"]).suggestions.isEmpty)
    }

    func testUnseenMediaDoesNotSupplyAVisualSourceOrPriorViewing() throws {
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
            ocrTranscript: "[Other] [Shared an image]", mode: .ambientGhost, hasSpeakerLabels: true, targetMedia: .image)
        let response = try XCTUnwrap(LocalReply(request, config: .init()))
        for choice in ["Just saw that one", "I watched it", "It's from a cat video", "Found it on a forum"] {
            XCTAssertTrue(response.bundle(from: [choice]).suggestions.isEmpty, choice)
        }
        XCTAssertEqual(response.bundle(from: ["where's this from?"]).suggestions.first?.text, "where's this from?")
        XCTAssertEqual(response.bundle(from: ["where do u think it's from?"]).suggestions.first?.text,
                       "where do u think it's from?")
    }

    func testCheckForCopiesAgainAfterVoiceAbbreviations() throws {
        let voice = PersonalVoice(turns: [.init(text: "see u later", author: .me), .init(text: "thank u", author: .me)])
        let reply = try turn("[Other] when should we meet u?", voice: voice)
        let options = reply.bundle(from: ["when should we meet you?", "after you finish", "after u finish"])
        XCTAssertEqual(options.suggestions.map(\.text), ["after u finish"])
    }

    func testAsksAboutTheirPreferenceWithoutInventingMyExperience() throws {
        for question in ["Did you like the old train station more or the view from the bridge?",
                         "which view did u like best?", "what was your favourite part of the trip?",
                         "which one do you prefer?", "do you prefer the bridge?"] {
            let reply = try turn("[Other] " + question)
            XCTAssertEqual(reply.fields[3], "which")
            let options = reply.bundle(from: [" one did you enjoy more?", " one? I preferred the bridge", " one did I book?"])
            XCTAssertEqual(options.suggestions.map(\.text), ["which one did you enjoy more?"])
        }
        for question in ["did u enjoy the show?", "how did you like the show?", "what did you like about the show?",
                         "what did you think of the show?"] {
            let reply = try turn("[Other] " + question)
            XCTAssertEqual(reply.fields[3], "what part")
            XCTAssertEqual(reply.bundle(from: [" did you like most?"]).suggestions.first?.text, "what part did you like most?")
        }
        let drafted = try turn("[Other] did you enjoy the show?", draft: "I loved")
        XCTAssertEqual(drafted.bundle(from: ["I loved the music"]).suggestions.first?.text, "I loved the music")
    }

    func testRequestsStayWithThePersonBeingAsked() throws {
        let tickets = try turn("[Other] i booked my train tickets\n[Other] did you book yours?")
        XCTAssertEqual(tickets.bundle(from: [" time did you book?", " route?", " dates were you thinking?"]).suggestions.map(\.text),
                       ["what route?", "what dates were you thinking?"])
        let edits = try turn("[Other] could u please send me the changes?")
        XCTAssertEqual(edits.bundle(from: [" version did u send?", " did you want me to send?"]).suggestions.map(\.text),
                       ["what did you want me to send?"])
        let custom = try turn("[Other] could u please send me the changes?", style: "Keep it casual")
        XCTAssertEqual(custom.bundle(from: ["what version did you send?", "which changes?"]).suggestions.map(\.text),
                       ["which changes?"])
        let draft = try turn("[Other] could u please send me the changes?", draft: "I'll send", style: "Keep it casual")
        XCTAssertEqual(draft.bundle(from: ["I'll send them over"]).suggestions.map(\.text), ["I'll send them over"])
    }

    func testAvailabilityQuestionsAndRequestsForIdeasStayDistinct() throws {
        for question in ["does tomorrow work for u?", "what time can you meet?", "when are you free?"] {
            XCTAssertEqual(try turn("[Other] " + question).fields[3], "what")
        }
        for question in ["can you suggest a movie?", "which movie should we watch?", "what if we tried pottery?",
                         "could you please suggest a movie?", "can u recommend a film?",
                         "hey could you maybe recommend a film?"] {
            let reply = try turn("[Other] " + question)
            XCTAssertEqual(reply.fields[3], "", question)
            XCTAssertEqual(reply.bundle(from: ["try a mystery"]).suggestions.map(\.text), ["try a mystery"], question)
        }
    }

    func testPersonalFollowUpsRespectLanguageAndCustomStyle() throws {
        let custom = try turn("[Other] did you like the play?", style: "Reply in Spanish")
        XCTAssertEqual(custom.fields[3], "")
        XCTAssertEqual(custom.bundle(from: ["¿Qué te gustó más?", "I liked it", "Me encantó la obra"]).suggestions.map(\.text),
                       ["¿Qué te gustó más?"])
        let spanish = try turn("[Other] ¿Estás libre mañana?")
        XCTAssertEqual(spanish.fields[3], "")
        XCTAssertEqual(spanish.bundle(from: ["¿a qué hora?", "estoy libre mañana", "¿estoy libre mañana?"]).suggestions.map(\.text),
                       ["¿a qué hora?"])
        let draft = try turn("[Other] ¿Estás libre mañana?", draft: "estoy libre")
        XCTAssertEqual(draft.bundle(from: ["estoy libre mañana"]).suggestions.map(\.text), ["estoy libre mañana"])
    }
}
