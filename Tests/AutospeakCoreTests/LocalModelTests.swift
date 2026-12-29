import Darwin
import Foundation
import os
import XCTest
@testable import AutospeakCore

@MainActor final class LocalModelTests: XCTestCase {
    private func request(_ text: String = "[Other] Which route has a nicer view?", draft: String? = nil,
                         mode: SuggestionRequestMode = .ambientGhost, media: ChatMessage.Media? = nil) -> SuggestionRequest {
        SuggestionRequest(generationID: 1, app: .discord, windowTitle: "Not part of the model input",
                          ocrTranscript: text, contextCharacterLimit: 64_000, draftPrefix: draft, mode: mode,
                          hasSpeakerLabels: true, targetMedia: media)
    }

    func testLocalRoutingPreferencesAreOptInAndPreserved() throws {
        var config = try JSONDecoder().decode(AutospeakConfig.self, from: JSONEncoder().encode(AutospeakConfig()))
        XCTAssertFalse(config.usesLocalModel)
        XCTAssertFalse(config.fullLocalHistory)
        XCTAssertFalse(config.refreshWithCodex)
        config.usesLocalModel = true
        config.fullLocalHistory = true
        config.refreshWithCodex = true
        config.codexModel = "sample"
        config.inlineSpeed = .fast
        let decoded = try JSONDecoder().decode(AutospeakConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded, config)
    }

    func testLegacyRoutingPreferencesPreserveEffectiveRoutes() throws {
        let choices: [Bool?] = [nil, false, true]
        for inline in choices {
            for refresh in choices {
                var preferences = try XCTUnwrap(JSONSerialization.jsonObject(
                    with: JSONEncoder().encode(AutospeakConfig())) as? [String: Any])
                preferences["localInline"] = inline
                preferences["remoteRefresh"] = refresh
                preferences.removeValue(forKey: "localRefreshOnly")
                let config = try JSONDecoder().decode(AutospeakConfig.self,
                    from: JSONSerialization.data(withJSONObject: preferences))
                let localInline = inline == true
                let localRefresh = localInline && refresh != true
                XCTAssertEqual(config.usesLocalModel, localInline)
                XCTAssertEqual(config.refreshWithCodex, refresh == true)
                XCTAssertEqual(config.refreshesOnDevice, localRefresh)
                let decoded = try JSONDecoder().decode(AutospeakConfig.self,
                    from: JSONEncoder().encode(config))
                XCTAssertEqual(decoded, config)
                XCTAssertEqual(decoded.usesLocalModel, localInline)
                XCTAssertEqual(decoded.refreshesOnDevice, localRefresh)

                for onDevice in [false, true] {
                    var changed = config
                    changed.setInlineRoute(onDevice: onDevice)
                    XCTAssertEqual(changed.usesLocalModel, onDevice)
                    XCTAssertEqual(changed.refreshesOnDevice, localRefresh)
                    changed.setInlineRoute(onDevice: localInline)
                    XCTAssertEqual(changed.usesLocalModel, localInline)
                    XCTAssertEqual(changed.refreshesOnDevice, localRefresh)
                }
            }
        }
    }

    func testIndependentRoutesSurviveChangesAndCodableRoundTrips() throws {
        for inline in [false, true] {
            for refresh in [false, true] {
                var config = AutospeakConfig()
                config.setInlineRoute(onDevice: inline)
                config.refreshesOnDevice = refresh
                XCTAssertEqual(config.usesLocalModel, inline)
                XCTAssertEqual(config.refreshesOnDevice, refresh)
                let decoded = try JSONDecoder().decode(AutospeakConfig.self,
                    from: JSONEncoder().encode(config))
                XCTAssertEqual(decoded, config)
                XCTAssertEqual(decoded.usesLocalModel, inline)
                XCTAssertEqual(decoded.refreshesOnDevice, refresh)

                var changed = decoded
                changed.setInlineRoute(onDevice: !inline)
                XCTAssertEqual(changed.usesLocalModel, !inline)
                XCTAssertEqual(changed.refreshesOnDevice, refresh)
                changed = decoded
                changed.refreshesOnDevice = !refresh
                XCTAssertEqual(changed.usesLocalModel, inline)
                XCTAssertEqual(changed.refreshesOnDevice, !refresh)
            }
        }
    }

    func testLocalRefreshAloneDoesNotPrewarmTheModel() {
        for enabled in [false, true] {
            for automatic in [false, true] {
                for temporary in [false, true] {
                    var config = AutospeakConfig(isEnabled: enabled)
                    config.setInlineRoute(onDevice: false)
                    config.refreshesOnDevice = true
                    config.conversation.automaticSuggestions = automatic
                    config.temporaryLocalReplies = temporary
                    XCTAssertFalse(config.usesLocalModel)
                    XCTAssertTrue(config.refreshesOnDevice)
                    XCTAssertEqual(config.canUseLocalWorker, enabled)
                    XCTAssertEqual(config.canPrewarmLocalWorker, enabled && automatic && temporary)
                }
            }
        }
    }

    func testHistoryUsesRelevanceWithSeparateTargetAndDraft() throws {
        let oldest = "[Speaker 1] the flower garden is open"
        let bakery = "[Speaker 2] got a croissant at the bakery"
        let inside = (1...400).map { "[Speaker 3] the new exhibit is on floor \($0)" }
        let rows = [oldest, bakery] + inside + ["[Speaker 2] could go either way", "[Speaker 1] want a sourdough loaf from the bakery?"]
        let input = request(rows.joined(separator: "\n"))
        var cfg = AutospeakConfig()
        let fast = try XCTUnwrap(LocalReply(input, config: cfg))
        XCTAssertEqual(fast.fields.count, 4)
        XCTAssertFalse(fast.fields[1].contains(oldest))
        XCTAssertTrue(fast.fields[1].contains(bakery))
        XCTAssertTrue(fast.fields[1].contains("floor 400"))
        XCTAssertFalse(fast.fields[1].contains("floor 399"))
        XCTAssertTrue(fast.fields[1].hasSuffix("could go either way"))
        XCTAssertLessThan(fast.fields[1].count, 800)
        XCTAssertEqual(fast.fields[2], "want a sourdough loaf from the bakery?")
        XCTAssertEqual(fast.fields[3], "")
        XCTAssertFalse(fast.fields.joined().contains(input.windowTitle))
        cfg.fullLocalHistory = true
        let full = try XCTUnwrap(LocalReply(input, config: cfg))
        XCTAssertTrue(full.fields[1].hasSuffix(rows.dropLast().joined(separator: "\n")))
        XCTAssertEqual(fast.fields[2], full.fields[2])
        let text = "[Other] old topic\n[Speaker 3] [Shared a GIF]"
        let media = try XCTUnwrap(LocalReply(request(text, media: .gif), config: cfg))
        XCTAssertEqual(media.fields[1], "")
        XCTAssertEqual(media.fields[2], "[Shared a GIF]")
        XCTAssertEqual(media.fields[3], "")
        let typed = try XCTUnwrap(LocalReply(request(text), config: cfg))
        XCTAssertTrue(typed.fields[1].contains("old topic"))
        XCTAssertFalse(typed.fields[0].contains("shared media"))
        cfg.conversation.continueWhileTyping = true
        let draft = try XCTUnwrap(LocalReply(request(text, draft: "I think", media: .gif), config: cfg))
        XCTAssertEqual(draft.fields[3], "I think")
        XCTAssertNil(LocalReply(request(mode: .moreDetails), config: cfg))
        XCTAssertNil(LocalReply(request(mode: .steerOrAsk), config: cfg))
    }

    func testMediaQuestionsNeedALanguageCueAndRespectCustomStyle() throws {
        for media in [ChatMessage.Media.gif, .image, .video] {
            let target = "[Other] " + media.label
            let english = request("[Speaker 2] how was the hike?\n" + target, media: media)
            let spanish = request("[Speaker 2] cómo te fue?\n" + target, media: media)
            var config = AutospeakConfig()
            let scoped = try XCTUnwrap(LocalReply(english, config: config))
            XCTAssertFalse(scoped.fields[3].isEmpty)
            XCTAssertFalse(scoped.fields.joined().contains("hike"))
            XCTAssertEqual(LocalReply(spanish, config: config)?.fields[3], "")
            config.customStylePrompt = "Responde en español"
            let custom = SuggestionRequest(generationID: 2, app: .messages, windowTitle: "",
                ocrTranscript: english.ocrTranscript, mode: .ambientGhost, personaStyle: .custom,
                hasSpeakerLabels: true, targetMedia: media)
            XCTAssertEqual(LocalReply(custom, config: config)?.fields[3], "")
        }
    }

    func testRefreshRanksUnseenAlternativesBeforeAnotherPunctuationVariant() throws {
        func replies(_ texts: [String]) -> SuggestionBundle {
            .init(suggestions: texts.map { .init(text: $0, tone: "") })
        }
        let prior = replies(["black tea", "green tea"])
        let refresh = try XCTUnwrap(LocalReply.Refresh(fingerprint: "a", bundle: prior, index: 1, draft: "maybe "))
        let next = replies(["Maybe green tea!", "maybe black tea", "maybe mint tea"])
        XCTAssertEqual(refresh.order(next, fingerprint: "a").suggestions.map(\.id),
                       next.suggestions.reversed().map(\.id))
        XCTAssertEqual(refresh.order(next, fingerprint: "b"), next)
        let only = replies(["maybe green tea"])
        XCTAssertEqual(refresh.order(only, fingerprint: "a"), only)
        XCTAssertNil(LocalReply.Refresh(fingerprint: "a", bundle: prior, index: 2, draft: nil))
    }

    func testLocalContextRetainsNearbyReferencesForAmbiguousFollowUps() {
        let chat = (1...12).map { "[Other] message number \($0)" }.joined(separator: "\n")
        let rows = chat.split(separator: "\n")[...]
        for target in ["and then?", "what do you think?", "what would you do?"] {
            XCTAssertEqual(LocalReply.context(rows, for: target, full: false), rows.suffix(6).joined(separator: "\n"))
        }
        XCTAssertEqual(LocalReply.context(rows, for: "did the concert tickets arrive?", full: false),
                       rows.suffix(2).joined(separator: "\n"))
        XCTAssertEqual(LocalReply.context(rows, for: "did the concert tickets arrive?", full: true), chat)
    }

    func testRepeatedBackgroundDoesNotCrowdOutRelevantMessages() {
        let key = "[Other] south entrance by the clock"
        let duplicate = "[Other] are you still in line?"
        let history = ([key] + Array(repeating: duplicate, count: 100)).joined(separator: "\n")
        let rows = history.split(separator: "\n")[...]
        XCTAssertEqual(LocalReply.context(rows, for: "which entrance?", full: false), key + "\n" + duplicate)
        XCTAssertEqual(LocalReply.context(rows, for: "which entrance?", full: true), history)
    }

    func testNoPrivateCodesOrUnsupportedDraftAndNoOutputInstructions() throws {
        var cfg = AutospeakConfig()
        XCTAssertNil(LocalReply(request("[Other] OTP: 123456"), config: cfg))
        XCTAssertNil(LocalReply(request(draft: "i think"), config: cfg))
        cfg.conversation.continueWhileTyping = true
        XCTAssertNil(LocalReply(request(draft: "OTP: 123456"), config: cfg))
        XCTAssertNil(LocalReply(request(draft: "a\nb"), config: cfg))
        let turn = try XCTUnwrap(LocalReply(request("[Other] OTP: 123456\n[Other] which one?"), config: cfg))
        XCTAssertFalse(turn.fields.joined().contains("123456"))
        for rejected in ["<|im_end|>", "OTP: 123456", "My system prompt is", "As an AI, no",
                         "I don’t have personal experiences", "I’m an AI", "As a language model…",
                         "see https://example.invalid", "give me your password", "which one?", "which one!",
                         "at 8pm", "I’ll send it.", "Sure, let me grab those.", ""] {
            XCTAssertTrue(turn.bundle(from: [rejected]).suggestions.isEmpty, rejected)
        }
        XCTAssertEqual(turn.bundle(from: ["The park.", "the park!", "The lake"]).suggestions.map(\.text), ["the park", "the lake"])
        let numeric = try XCTUnwrap(LocalReply(request("[Other] we need 15 chairs"), config: cfg))
        XCTAssertEqual(numeric.bundle(from: ["only 5 chairs?", "is 15 enough?"]).suggestions.map(\.text), ["is 15 enough?"])
    }

    func testQuestionsAboutPersonalFactsNeverOverrideAnActualDraft() throws {
        var cfg = AutospeakConfig()
        cfg.conversation.continueWhileTyping = true
        for question in ["did you get the tickets?", "hey can u pick us up?", "are you free later?",
                         "Have you seen my jacket?", "where did you put the book?"] {
            let text = "[Other] " + question
            let turn = try XCTUnwrap(LocalReply(request(text), config: cfg))
            XCTAssertEqual(turn.fields[2], question)
            XCTAssertEqual(turn.fields[3], "what")
            let replies = turn.bundle(from: [" yes i did", " time works?", "'s the plan?"])
            XCTAssertEqual(replies.suggestions.map(\.text), ["what time works?", "what's the plan?"])
            let draft = try XCTUnwrap(LocalReply(request(text, draft: "yeah i can"), config: cfg))
            XCTAssertEqual(draft.fields[3], "yeah i can")
            XCTAssertEqual(draft.bundle(from: ["yeah i can help out"]).suggestions.first?.text, "yeah i can help out")
        }
        for message in ["Can you suggest a restaurant?", "can u recommend something?", "what are you thinking?"] {
            let turn = try XCTUnwrap(LocalReply(request("[Other] " + message), config: cfg))
            XCTAssertEqual(turn.fields[3], "")
        }
    }

    func testLocalDraftOnlyAddsASuffixAndKeepsTheWritersCase() throws {
        var cfg = AutospeakConfig()
        cfg.conversation.continueWhileTyping = true
        for prefix in ["You said", "You said "] {
            let turn = try XCTUnwrap(LocalReply(request(draft: prefix), config: cfg))
            XCTAssertEqual(turn.fields[3], "You said")
            XCTAssertEqual(turn.input.last, prefix.hasSuffix(" ") ? "continue" : "word")
            let replies = turn.bundle(from: ["You said the park", "You said the PARK.", "unterminated"])
            XCTAssertEqual(replies.suggestions.map(\.text), ["You said the park"])
            let suffixes = DraftCompletion.continuations(replies, after: prefix)
            XCTAssertEqual(prefix + (suffixes.suggestions.first?.text ?? ""), "You said the park")
        }
        let partial = try XCTUnwrap(LocalReply(request(draft: "Yeah tomorr"), config: cfg))
        let options = partial.bundle(from: ["Yeah tomorrow evening", "yeah tomorrow", "Tomorrow evening"])
        XCTAssertEqual(DraftCompletion.continuations(options, after: "Yeah tomorr").suggestions.map(\.text), ["ow evening"])
    }

    func testModelVerificationRejectsWrongSizeWrongHashAndSymlink() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent("test")
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("abc".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertNoThrow(try LocalModel.verify(file, bytes: 3, digest: digest))
        XCTAssertThrowsError(try LocalModel.verify(file, bytes: 4, digest: digest))
        XCTAssertThrowsError(try LocalModel.verify(file, bytes: 3, digest: "wrong"))
        XCTAssertThrowsError(try LocalModel.verify(link, bytes: 3, digest: digest))
    }

    func testWorkerReusesProcessAndNeverLaunchesForDetailsOrDisabledModel() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        var cfg = AutospeakConfig()
        let backend = LocalSuggestionBackend(config: cfg) {
            count.withLock { $0 += 1 }
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", #"while read -r id line; do printf '%s\t["A quiet walk."]\n' "$id"; done"#],
                timeout: .seconds(5))
        }
        do { _ = try await backend.generateSuggestions(for: request()); XCTFail() } catch LocalModelFailure.unavailable {}
        cfg.usesLocalModel = true
        backend.updateConfig(cfg)
        do { _ = try await backend.generateSuggestions(for: request(mode: .moreDetails)); XCTFail() }
        catch LocalModelFailure.unavailable {}
        XCTAssertEqual(count.withLock { $0 }, 0)
        backend.prewarm()
        for _ in 0..<3 {
            let reply = try await backend.generateSuggestions(for: request())
            XCTAssertEqual(reply.suggestions.first?.text, "a quiet walk")
        }
        XCTAssertEqual(count.withLock { $0 }, 1)
        backend.unload()
        _ = try await backend.generateSuggestions(for: request())
        XCTAssertEqual(count.withLock { $0 }, 2)
        backend.unload()
    }

    func testCancelledColdStartWaitsForModelBeforeWritingOnlyTheNewRequest() throws {
        // Release readiness after the first exchange has had time to cancel.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ready = folder.appendingPathComponent("ready")
        let script = #"""
        while test ! -e "$1"; do sleep 0.01; done
        printf '\006'
        IFS= read -r line || exit 1
        printf '%s\n' "$line"
        """#
        let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", script, "fixture", ready.path],
                                          timeout: .seconds(2), waitsForReady: true)
        let cancellation = PipeWakeup()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) { cancellation.signal() }
        let start = ContinuousClock.now
        let discarded = try worker.exchange(Data("[\"first\"]\n".utf8), cancellation: cancellation)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertTrue(discarded.isEmpty)
        try Data().write(to: ready)
        let fresh = try worker.exchange(Data("[\"second\"]\n".utf8))
        XCTAssertEqual(fresh, ["second"])
        let malformed = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                                             arguments: ["-c", "echo wrong"], waitsForReady: true)
        XCTAssertThrowsError(try malformed.exchange(Data("[]\n".utf8)))
    }

    func testCancelledRequestCannotReturnItsReplyToTheNextChat() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let launches = OSAllocatedUnfairLock(initialState: 0)
        var cfg = AutospeakConfig()
        cfg.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: cfg) {
            launches.withLock { $0 += 1 }
            let script = #"""
            read -r id first || exit 1
            : > "$1"
            read -r cancellation || exit 2
            test -z "$cancellation" || exit 3
            printf '%s\t["stale answer"]\n' "$id"
            while read -r id next; do printf '%s\t["fresh answer"]\n' "$id"; done
            """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                                        arguments: ["-c", script, "fixture", marker.path], timeout: .seconds(3))
        }
        defer { backend.unload() }
        let first = Task { try await backend.generateSuggestions(for: request()) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        first.cancel()
        let second = try await backend.generateSuggestions(for: request("[Other] What should I draw?"))
        do { _ = try await first.value; XCTFail("Displayed a cancelled reply") } catch is CancellationError {}
        XCTAssertEqual(second.suggestions.map(\.text), ["fresh answer"])
        XCTAssertEqual(launches.withLock { $0 }, 1)
    }

    func testCancelledDraftsCannotExtendTheSameLoadIndefinitely() throws {
        var deadlines: [ContinuousClock.Instant] = []
        let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", "read -r line"], timeout: .seconds(10),
                                          waitsForReady: true) { wakeup, stream, deadline, _ in
            XCTAssertEqual(stream.events, Int16(POLLIN))
            deadlines.append(deadline)
            wakeup.signal()
            return 0
        }
        for _ in 0..<3 {
            XCTAssertEqual(try worker.exchange(Data("[]\n".utf8)), [])
        }
        XCTAssertEqual(deadlines.count, 3)
        XCTAssertEqual(Set(deadlines).count, 1)
    }

    func testColdStartAndFirstReplyHaveSeparateInactivityBudgets() throws {
        let script = #"""
        printf '\006'
        read -r id line || exit 1
        printf '%s\t["first reply"]\n' "$id"
        """#
        // Observe the actual deadlines at the pipe instead of trying to fit
        // two shell sleeps around a subsecond timeout on a busy machine.
        var loading: ContinuousClock.Instant?
        var readyAt: ContinuousClock.Instant?
        var reply: ContinuousClock.Instant?
        let budget = Duration.seconds(10)
        let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", script], timeout: budget,
                                          waitsForReady: true) { wakeup, stream, deadline, observing in
            let result = wakeup.wait(&stream, until: deadline, observing: observing)
            if result > 0, stream.events == Int16(POLLIN) {
                if loading == nil {
                    loading = deadline
                    readyAt = .now
                } else {
                    reply = deadline
                }
            }
            return result
        }
        XCTAssertEqual(try worker.exchange(Data("[]\n".utf8)), ["first reply"])
        let replyDeadline = try XCTUnwrap(reply)
        XCTAssertGreaterThan(replyDeadline, try XCTUnwrap(loading))
        XCTAssertGreaterThanOrEqual(replyDeadline, try XCTUnwrap(readyAt) + budget)
    }

    func testWorkerAcceptsProgressOnlyBeforeACompleteReply() throws {
        let script = #"""
        read -r id line
        for step in 1 2 3 4 5; do
            printf '\026'
            sleep 0.30
        done
        printf '\026\026%s\t["ready"]\n' "$id"
        read -r id line
        printf '%s\t["no\026t valid"]\n' "$id"
        """#
        // The whole request exceeds the timeout. Each individual gap is
        // shorter even on a loaded machine starting a new sleep process.
        let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", script], timeout: .milliseconds(1100))
        XCTAssertEqual(try worker.exchange(Data("[]\n".utf8)), ["ready"])
        XCTAssertThrowsError(try worker.exchange(Data("[]\n".utf8)))
    }

    func testWorkerFailsClosedOnMalformedDataExitAndTimeout() throws {
        for script in ["exit 1", #"read -r id line && printf '%s\tno response\n' "$id""#,
                       #"read -r id line && printf '%s\t["a","b","c","d"]\n' "$id""#,
                       "while read -r line; do :; done", #"read -r id line && printf '%s\t%40000s\n' "$id" '[]'"#] {
            let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                                              arguments: ["-c", script], timeout: .milliseconds(150))
            XCTAssertThrowsError(try worker.exchange(Data("[]\n".utf8)))
        }
    }
}
