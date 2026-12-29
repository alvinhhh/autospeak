import XCTest
@testable import AutospeakCore

final class DraftRestartTests: XCTestCase {
    private func bundles(_ responses: [String], after draft: String) throws -> [SuggestionBundle] {
        var config = AutospeakConfig()
        config.personaStyle = .casualLowercase
        config.maxGhostTextCharacters = 140
        config.conversation.continueWhileTyping = true
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
            ocrTranscript: "[Other] any thoughts?", draftPrefix: draft, mode: .ambientGhost,
            personaStyle: config.personaStyle, hasSpeakerLabels: true)
        let local = try XCTUnwrap(LocalReply(request, config: config))
        let bundle = SuggestionBundle(suggestions: responses.map { .init(text: $0, tone: "") })
        return [local.bundle(from: responses),
                PromptSanitizer.sanitizeBundle(bundle, maxGhostCharacters: 140, request: request)]
    }

    func testGluedWholeTwoWordRestartsAreRemovedWithoutDroppingOtherChoices() throws {
        let cases: [(String, [String], String)] = [
            ("nos vemos", ["nos vemos mañana", "NOS VEMOS mañana",
                           "Nos Vemos mañana", "nOs VeMoS mañana"], " mañana"),
            ("see you", ["see you tomorrow", "SEE YOU tomorrow", "See You tomorrow", "See you!"], " tomorrow"),
            ("à bientôt", ["À BIENTÔT", "à bientôt, oui"], " alors")
        ]
        for (draft, restarts, validSuffix) in cases {
            let valid = draft + validSuffix
            for restart in restarts {
                let broken = draft + restart
                XCTAssertNil(DraftCompletion.suffix(of: broken, after: draft), broken)
                for bundle in try bundles([broken, valid], after: draft) {
                    XCTAssertEqual(bundle.suggestions.map(\.text), [valid], broken)
                    XCTAssertEqual(DraftCompletion.continuations(bundle, after: draft).suggestions.map(\.text),
                                   [validSuffix], broken)
                }
            }
        }
    }

    func testGluedContractionRestartsAreRemovedWithoutDroppingOtherChoices() throws {
        let cases: [(String, String, String)] = [
            ("I can't", "can't", " wait"),
            ("I can’t", "can't", " wait"),
            ("i don't", "don’t", " know"),
            ("i don’t", "don’t", " know"),
            ("can't", "can't", " wait"),
            ("can’t", "can’t", " wait"),
            ("i guess we’ll", "we'll", " see")
        ]
        for (draft, contraction, validSuffix) in cases {
            let valid = draft + validSuffix
            for restart in [contraction, contraction.uppercased()] {
                let broken = draft + restart + validSuffix
                XCTAssertNil(DraftCompletion.suffix(of: broken, after: draft), broken)
                for bundle in try bundles([broken, valid], after: draft) {
                    XCTAssertEqual(bundle.suggestions.map(\.text), [valid], broken)
                    XCTAssertEqual(DraftCompletion.continuations(bundle, after: draft).suggestions.map(\.text),
                                   [validSuffix], broken)
                }
            }
        }
    }

    func testSeparatedRepetitionAndLegitimateJoinsSurviveBothPipelines() throws {
        let cases: [(String, String, String)] = [
            ("nos vemos", "nos vemos nos vemos mañana", " nos vemos mañana"),
            ("nos vemos", "nos vemos, nos vemos mañana", ", nos vemos mañana"),
            ("nos vemos", "nos vemos—nos vemos mañana", "—nos vemos mañana"),
            ("nos vemos ", "nos vemos nos vemos mañana", "nos vemos mañana"),
            ("nos vemos  ", "nos vemos nos vemos mañana", "nos vemos mañana"),
            ("nos ve", "nos vemos mañana", "mos mañana"),
            ("see yo", "see you tomorrow", "u tomorrow"),
            ("I can't", "I can't can't wait", " can't wait"),
            ("I can’t", "I can’t can’t wait", " can’t wait"),
            ("i don’t", "i don’t don’t know", " don’t know"),
            ("I can", "I can't wait", "'t wait"),
            ("I can", "I can’t wait", "’t wait"),
            ("I can'", "I can't wait", "t wait"),
            ("I can’", "I can’t wait", "t wait"),
            ("say bye", "say byebye", "bye"),
            ("ha", "haha", "ha"),
            ("再见", "再见再见明天", "再见明天"),
            ("今日は", "今日はどう？", "どう？"),
            ("nos vemos", "nos vemos明天", "明天")
        ]
        for (draft, full, suffix) in cases {
            XCTAssertEqual(DraftCompletion.suffix(of: full, after: draft), suffix, full)
            for bundle in try bundles([full], after: draft) {
                XCTAssertEqual(bundle.suggestions.map(\.text), [full], full)
                XCTAssertEqual(DraftCompletion.continuations(bundle, after: draft).suggestions.map(\.text),
                               [suffix], full)
            }
        }
    }

    func testOpeningAndClosingQuotesAreOutsideTheContraction() {
        for draft in ["He said 'can't", "He said ‘can’t", "He said ’can't"] {
            XCTAssertNil(DraftCompletion.suffix(of: draft + "can't wait'", after: draft))
            XCTAssertNil(DraftCompletion.suffix(of: draft + "CAN’T’", after: draft))
            XCTAssertEqual(DraftCompletion.suffix(of: draft + " wait'", after: draft), " wait'")
        }
        XCTAssertEqual(DraftCompletion.suffix(of: "say 'haha'", after: "say 'ha"), "ha'")
    }
}
