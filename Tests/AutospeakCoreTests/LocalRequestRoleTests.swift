import XCTest
@testable import AutospeakCore

final class LocalRequestRoleTests: XCTestCase {
    private func turn(_ message: String, draft: String? = nil, style: String? = nil) throws -> LocalReply {
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        if let style {
            config.personaStyle = .custom
            config.customStylePrompt = style
        }
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
            ocrTranscript: "[Other] " + message, draftPrefix: draft, mode: .ambientGhost,
            personaStyle: config.personaStyle, hasSpeakerLabels: true)
        return try XCTUnwrap(LocalReply(request, config: config))
    }

    private func suggestions(_ choices: [String], for reply: LocalReply) -> [String] {
        let opening = reply.fields[3]
        return reply.bundle(from: choices.map { String($0.dropFirst(opening.count)) }).suggestions.map(\.text)
    }

    func testSlidesRequestKeepsUsefulClarifications() throws {
        let reply = try turn("Could you send me the slides?")
        XCTAssertEqual(reply.fields[3], "what")
        XCTAssertEqual(suggestions(["what have you sent so far?", "what should I send?",
                                    "what have you got in mind?"], for: reply),
                       ["what should i send?", "what have you got in mind?"])
        for question in ["what did you want me to send?", "what have you asked me to send?",
                         "what are you hoping I send?", "what format should I send them in?",
                         "what did you end up wanting me to send?"] {
            XCTAssertEqual(suggestions([question], for: reply), [question.lowercased()], question)
        }
    }

    func testRecognizedRequestsKeepCompletedAndOngoingActionsWithTheWriter() throws {
        let actions = [
            ("book", "booked", "booking", "rooms", "book a room for Friday"),
            ("order", "ordered", "ordering", "dishes", "order lunch for the team"),
            ("send", "sent", "sending", "slides", "send me the slides"),
            ("pay", "paid", "paying", "invoices", "pay the invoice"),
            ("buy", "bought", "buying", "tickets", "buy the train tickets"),
            ("reserve", "reserved", "reserving", "seats", "reserve two seats"),
            ("email", "emailed", "emailing", "files", "email me the agenda"),
            ("ship", "shipped", "shipping", "samples", "ship the samples")
        ]
        for (action, completed, ongoing, item, request) in actions {
            let reply = try turn("Could you please \(request)?")
            XCTAssertEqual(reply.fields[3], "what", request)
            for question in ["what \(item) have you \(completed) so far?",
                             "what did you \(action)?", "what are you \(ongoing)?",
                             "what have you been \(ongoing)?"] {
                XCTAssertTrue(suggestions([question], for: reply).isEmpty, request + " -> " + question)
            }
            let clarification = "what should I \(action)?"
            XCTAssertEqual(suggestions([clarification], for: reply), [clarification.lowercased()], request)
        }
    }

    func testSendRequestRejectsAuxiliariesContractionsAndAdverbs() throws {
        let reply = try turn("could u please send me the changes?")
        for question in ["what have u sent so far?", "what have you already sent?",
                         "what've you just sent?", "what’ve u sent so far?",
                         "what had you previously sent?", "what'd you send?",
                         "what did u actually send?", "what haven’t you sent yet?",
                         "what have you not sent?", "what’re u still sending?",
                         "what were you sending?", "what have you already been sending?",
                         "what have you been recently sending?", "what did you end up sending?",
                         "what have you ended up sending?"] {
            XCTAssertTrue(suggestions([question], for: reply).isEmpty, question)
        }
    }

    func testCollaboratorActionsRemainValidWhenTheyWereNotRequestedOfTheWriter() throws {
        for (message, question) in [
            ("I sent the draft slides to Maya.", "what have you sent so far?"),
            ("I've booked rooms for the team.", "what rooms have you booked?"),
            ("I'm shipping the samples today.", "what are you shipping?"),
            ("Can you suggest a way to organize the files?", "what have you sent so far?")
        ] {
            let reply = try turn(message)
            XCTAssertEqual(reply.fields[3], "", message)
            XCTAssertEqual(suggestions([question], for: reply), [question], message)
        }
    }

    func testCustomStyleKeepsLanguageSupportAndChecksEnglishRoleReversals() throws {
        let reply = try turn("Could you send me the slides?", style: "Reply in Spanish")
        XCTAssertEqual(reply.fields[3], "")
        XCTAssertEqual(suggestions(["what have you sent so far?", "¿Qué formato necesitas?",
                                    "¿Cuáles diapositivas necesitas?"], for: reply),
                       ["¿Qué formato necesitas?", "¿Cuáles diapositivas necesitas?"])
        XCTAssertTrue(suggestions(["which slides have you already sent?"], for: reply).isEmpty)
        XCTAssertEqual(suggestions(["which slides should I send?"], for: reply), ["which slides should I send?"])
    }

    func testDraftsKeepTheWritersChosenRole() throws {
        for (draft, completion) in [("I'll send", "I'll send the slides"),
                                    ("what have you sent", "what have you sent so far?")] {
            let reply = try turn("Could you send me the slides?", draft: draft, style: "Keep it casual")
            XCTAssertEqual(reply.bundle(from: [completion]).suggestions.map(\.text), [completion])
        }
    }
}
