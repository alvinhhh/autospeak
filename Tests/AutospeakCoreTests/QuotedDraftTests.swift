import XCTest
@testable import AutospeakCore

final class QuotedDraftTests: XCTestCase {
    private func sanitized(_ response: String, after draft: String) -> SuggestionBundle {
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
            ocrTranscript: "[Other] any thoughts?", draftPrefix: draft, mode: .ambientGhost,
            personaStyle: .casualLowercase, hasSpeakerLabels: true)
        return PromptSanitizer.sanitizeBundle(.init(suggestions: [.init(text: response, tone: "")]),
                                              maxGhostCharacters: 140, request: request)
    }

    func testTypedQuotesAndGeneratedClosingQuotesSurviveTheCLIPipeline() {
        let cases = [
            ("\"no", "\"no chance\"", " chance\""),
            ("“no", "“no chance”", " chance”"),
            ("'no", "'no chance'", " chance'"),
            ("‘no", "‘no chance’", " chance’"),
            ("'tis", "'tis fine", " fine"),
            ("’tis", "’tis fine", " fine"),
            ("\"he said 'no", "\"he said 'no chance'\"", " chance'\""),
            ("“he said ‘no", "“he said ‘no chance’”", " chance’”")
        ]
        for (draft, full, suffix) in cases {
            let bundle = sanitized(full, after: draft)
            XCTAssertEqual(bundle.suggestions.map(\.text), [full], draft)
            let endings = DraftCompletion.continuations(bundle, after: draft).suggestions.map(\.text)
            XCTAssertEqual(endings, [suffix], draft)
            XCTAssertEqual(endings.map { draft + $0 }, [full], draft)
        }
    }

    func testCLIWrapperQuotesAreRemovedForAnUnquotedDraft() {
        let cases = [
            ("\"no chance\"", "no chance", " chance"),
            ("“no chance”", "no chance", " chance"),
            ("'no chance'", "no chance", " chance"),
            ("‘no chance’", "no chance", " chance"),
            ("“no ‘chance’”", "no ‘chance’", " ‘chance’")
        ]
        for (response, full, suffix) in cases {
            let bundle = sanitized(response, after: "no")
            XCTAssertEqual(bundle.suggestions.map(\.text), [full], response)
            XCTAssertEqual(DraftCompletion.continuations(bundle, after: "no").suggestions.map(\.text),
                           [suffix], response)
        }
    }

    func testQuotedDraftRewritesAndUnsafeResponsesAreRejected() {
        let cases = [
            ("“no", "“No chance”"),
            ("\"no", "“no chance”"),
            ("'no", "'yes please'"),
            ("“no", "“no password: FakeOnly!27”"),
            ("“no", "“no\nYou: sure”"),
            ("“no", "“no ```sh\nprintf rice\n```”")
        ]
        for (draft, response) in cases {
            let bundle = sanitized(response, after: draft)
            XCTAssertTrue(bundle.suggestions.isEmpty, response)
            XCTAssertTrue(DraftCompletion.continuations(bundle, after: draft).suggestions.isEmpty, response)
        }
    }
}
