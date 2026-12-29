import CoreGraphics
import os
import XCTest
@testable import AutospeakCore

@MainActor private final class RetryRecordingBackend: SuggestionBackend {
    var requests: [SuggestionRequest] = []
    var error: (any Error)?
    var onResult: (() -> Void)?
    var emptyOutput = false
    var extendsDraft = true

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        if let error { throw error }
        onResult?()
        let text = extendsDraft ? request.draftPrefix.map { $0 + " go tomorrow" } ?? "the art museum" : "the art museum"
        return .init(suggestions: emptyOutput ? [] : [.init(text: text, tone: "")])
    }
}

@MainActor private final class RetryChat: WindowContextCapturing, TextInserting {
    var messages: [ChatMessage] = [.init("Which museum should we visit?", author: .other, id: "one")]
    var screenText: String?
    var denied = false
    var onUnavailable: (() -> Void)?
    var unavailableReads = 0
    var emptyReads = 0
    private let patch = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        if denied { throw AutospeakError.privacyBlocked("Access denied") }
        if unavailableReads > 0 {
            unavailableReads -= 1
            onUnavailable?()
            throw AutospeakError.captureUnavailable("Cannot verify messages")
        }
        if emptyReads > 0 {
            emptyReads -= 1
            return .init(transcript: "", page: .init(messages: []))
        }
        if let screenText { return .init(transcript: screenText, composerBackgroundPatch: patch) }
        return .init(transcript: "Museum conversation", page: .init(messages: messages), composerBackgroundPatch: patch)
    }

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        XCTFail("Retrying must not insert a reply")
        return false
    }
}

@MainActor private final class RetryScenario {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000_000))
    private let focus = UUID()
    let cli = RetryRecordingBackend(), local = RetryRecordingBackend(), chat = RetryChat()
    let coordinator: AutospeakCoordinator
    var backend: RetryRecordingBackend { coordinator.config.usesLocalModel ? local : cli }

    init(localModel: Bool, error: (any Error)? = nil) {
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.usesLocalModel = localModel
        config.provider = .claude
        config.providerModel = "model-one"
        config.conversation.instantSuggestions = false
        config.conversation.prepareRecentReplies = false
        config.conversation.continueWhileTyping = true
        config.conversation.localEmptyDelay = 0
        config.conversation.localTypingDelay = 0
        let time = time
        coordinator = AutospeakCoordinator(config: config, backend: cli, localBackend: local,
                                           capturer: chat, inserter: chat, clock: { time.withLock { $0 } })
        backend.error = error
    }

    func snapshot(_ draft: String? = nil) -> FocusedComposerSnapshot {
        .init(focusToken: focus, bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Friend",
              windowID: 42, windowFrameAX: CGRect(x: 0, y: 0, width: 600, height: 400),
              inputFrameAX: CGRect(x: 90, y: 340, width: 480, height: 30),
              caretFrameAX: CGRect(x: 195, y: 345, width: 0, height: 20), axRole: "AXTextField",
              isSecureField: false, isEmpty: draft == nil, draft: draft, placeholderValue: "iMessage", processID: 1234)
    }

    func begin(_ draft: String? = nil) async {
        await coordinator.handleFocusUpdate(snapshot(draft))
        await coordinator.pollCaptureIfNeeded()
    }

    func poll(at seconds: TimeInterval) async {
        time.withLock { $0 = start.addingTimeInterval(seconds) }
        await coordinator.pollCaptureIfNeeded()
    }
}

final class AutomaticRetryTests: XCTestCase {
    @MainActor private func assertStopped(_ s: RetryScenario, attempts: Int,
                                          file: StaticString = #filePath, line: UInt = #line) async {
        let c = s.coordinator, message = c.lastErrorMessage
        XCTAssertNotNil(message, file: file, line: line)
        for seconds in [301.0, 602.0, 903.0] {
            await s.poll(at: seconds)
            for _ in 0..<3 { await c.pollCaptureIfNeeded() }
            XCTAssertEqual(s.backend.requests.count, attempts, file: file, line: line)
            XCTAssertEqual(c.lastErrorMessage, message, file: file, line: line)
            if let message { XCTAssertEqual(c.status, .error(message), file: file, line: line) }
            XCTAssertFalse(c.awaitingDebounce, file: file, line: line)
            XCTAssertFalse(c.isBusy, file: file, line: line)
            XCTAssertNil(c.activeGhostText, file: file, line: line)
        }
        XCTAssertTrue((c.config.usesLocalModel ? s.cli : s.local).requests.isEmpty, file: file, line: line)
    }

    @MainActor func testTransientFailuresDebounceThenRetryOnceAtFiveSecondsThenStop() async {
        for local in [false, true] {
            let failures: [any Error] = local
                ? [LocalModelFailure.inference, LocalModelFailure.timeout]
                : [CLIError.timedOut, CLIError.failed(.claude), CLIError.invalid,
                   AutospeakError.codexTimedOut, AutospeakError.invalidModelResponse("Unusable reply"),
                   URLError(.networkConnectionLost)]
            for failure in failures {
                let s = RetryScenario(localModel: local, error: failure)
                s.coordinator.config.debounceSeconds = 2
                s.coordinator.config.conversation.localEmptyDelay = 2
                await s.begin()
                XCTAssertTrue(s.coordinator.awaitingDebounce)
                XCTAssertTrue(s.backend.requests.isEmpty)
                await s.poll(at: 2)
                XCTAssertEqual(s.backend.requests.count, 1)
                XCTAssertEqual(s.coordinator.nextRequestDelay, 5, accuracy: 0.001)
                await s.poll(at: 6.9)
                XCTAssertEqual(s.backend.requests.count, 1)
                await s.poll(at: 7)
                XCTAssertEqual(s.backend.requests.count, 2)
                XCTAssertFalse(s.coordinator.awaitingDebounce)
                await assertStopped(s, attempts: 2)
            }
        }
    }

    @MainActor func testValidAbstentionOrNonExtendingDraftDoesNotTriggerAnotherRequest() async {
        for local in [false, true] {
            for draft in [nil, "i could"] as [String?] {
                let s = RetryScenario(localModel: local)
                s.backend.emptyOutput = draft == nil
                s.backend.extendsDraft = false
                await s.begin(draft)
                XCTAssertEqual(s.backend.requests.count, 1)
                for seconds in [5.0, 301.0, 602.0, 903.0] { await s.poll(at: seconds) }
                XCTAssertEqual(s.backend.requests.count, 1)
                XCTAssertNil(s.coordinator.lastErrorMessage)
                XCTAssertNil(s.coordinator.activeGhostText)
            }
        }
    }

    @MainActor func testConfigurationFailuresStopImmediatelyButEveryOptionRStillWorks() async {
        let failures: [(Bool, any Error)] = [
            (false, CLIError.unavailable(.claude)), (false, CLIError.chooseModel(.claude)),
            (false, CLIError.missingModel), (false, AutospeakError.codexNotFound("Missing executable")),
            (false, AutospeakError.codexFailed(exitCode: 1, stderr: "Usage limit reached. Try again later.")),
            (false, AutospeakError.codexFailed(exitCode: -1, stderr: "Invalid model name.")),
            (false, AutospeakError.codexNotAuthenticated("Sign in required")), (true, LocalModelFailure.unavailable)
        ]
        for (local, failure) in failures {
            let s = RetryScenario(localModel: local, error: failure)
            await s.begin()
            XCTAssertEqual(s.backend.requests.count, 1)
            await assertStopped(s, attempts: 1)
            for count in 2...3 {
                await s.coordinator.handleKeyEvent(.keyR(modifiers: .option))
                XCTAssertEqual(s.backend.requests.count, count)
                XCTAssertNotNil(s.coordinator.lastErrorMessage)
            }
            s.backend.error = nil
            await s.coordinator.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(s.backend.requests.count, 4)
            XCTAssertNotNil(s.coordinator.activeGhostText)
            XCTAssertNil(s.coordinator.lastErrorMessage)
        }
    }

    @MainActor func testRefreshNewIncomingIdentityEffectiveSettingsAndDraftRecoverExhaustedInput() async {
        for local in [false, true] {
            for change in ["refresh", "incoming", "draft", local ? "style" : "model"] {
                let s = RetryScenario(localModel: local, error: AutospeakError.invalidModelResponse("No reply"))
                let c = s.coordinator
                await s.begin()
                await s.poll(at: 5)
                await s.poll(at: 301)
                XCTAssertEqual(s.backend.requests.count, 2)
                s.backend.error = nil
                switch change {
                case "refresh": await c.handleKeyEvent(.keyR(modifiers: .option))
                case "incoming":
                    s.chat.messages = [.init(s.chat.messages[0].text, author: .other, id: "two")]
                case "draft": await c.handleFocusUpdate(s.snapshot("i could"))
                case "model": c.config.providerModel = "model-two"
                default: c.config.personaStyle = .custom
                }
                if c.activeSnapshot == nil { await c.handleFocusUpdate(s.snapshot()) }
                await s.poll(at: 303)
                XCTAssertEqual(s.backend.requests.count, 3, change)
                XCTAssertNotNil(c.activeGhostText, change)
                XCTAssertNil(c.lastErrorMessage, change)
                if change == "draft" { XCTAssertEqual(s.backend.requests.last?.draftPrefix, "i could") }
            }
        }
    }

    @MainActor func testCosmeticSettingsDoNotResetExhaustedInput() async {
        for local in [false, true] {
            let s = RetryScenario(localModel: local, error: AutospeakError.invalidModelResponse("No reply"))
            await s.begin()
            await s.poll(at: 5)
            XCTAssertEqual(s.backend.requests.count, 2)
            let error = s.coordinator.lastErrorMessage
            s.coordinator.config.maxGhostTextCharacters += 20
            await s.coordinator.handleFocusUpdate(s.snapshot())
            XCTAssertEqual(s.coordinator.lastErrorMessage, error)
            await assertStopped(s, attempts: 2)
        }
    }

    @MainActor func testSuccessfulRetryClearsErrorAndDoesNotGenerateAgainForUnchangedInput() async {
        for local in [false, true] {
            let s = RetryScenario(localModel: local, error: AutospeakError.invalidModelResponse("No reply"))
            await s.begin()
            s.backend.error = nil
            await s.poll(at: 5)
            XCTAssertEqual(s.backend.requests.count, 2)
            XCTAssertNotNil(s.coordinator.activeGhostText)
            XCTAssertNil(s.coordinator.lastErrorMessage)
            for seconds in [301.0, 602.0, 903.0] { await s.poll(at: seconds) }
            XCTAssertEqual(s.backend.requests.count, 2)
            XCTAssertNil(s.coordinator.lastErrorMessage)
        }
    }

    @MainActor func testSwitchPreservesFailureLimitButClearMemoryAndPrivacyBoundaryForgetIt() async {
        for clear in [false, true] {
            let s = RetryScenario(localModel: false, error: CLIError.timedOut)
            let c = s.coordinator
            await s.begin()
            c.leaveForAnotherApp()
            XCTAssertNil(c.contextSummary)
            XCTAssertNil(c.lastErrorMessage)
            await s.poll(at: 6)
            await s.begin()
            XCTAssertEqual(s.cli.requests.count, 2)
            c.leaveForAnotherApp()
            await s.poll(at: 301)
            await s.begin()
            XCTAssertEqual(s.cli.requests.count, 2)
            XCTAssertNotNil(c.lastErrorMessage)
            c.leaveForAnotherApp()
            if clear { c.clearMemory() } else { c.discardPreparedReplies() }
            await s.poll(at: 602)
            s.cli.error = nil
            await s.begin()
            XCTAssertEqual(s.cli.requests.count, 3)
            XCTAssertNotNil(c.activeGhostText)
        }
    }

    @MainActor func testCompletedReplyWaitsForTheExactPageWithoutRunningInferenceAgain() async {
        for local in [false, true] {
            let s = RetryScenario(localModel: local)
            let c = s.coordinator
            s.chat.unavailableReads = 3
            await s.begin()
            await s.poll(at: 1)
            await s.poll(at: 2)
            XCTAssertTrue(s.backend.requests.isEmpty)
            s.backend.onResult = { [chat = s.chat] in chat.unavailableReads = 3 }
            await s.poll(at: 3)
            XCTAssertEqual(s.backend.requests.count, 1)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertNil(c.currentBundle)
            XCTAssertEqual(c.keyAction(for: .tab(modifiers: [])), .passThrough)
            await s.poll(at: 3.2)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertNil(c.currentBundle)
            XCTAssertFalse(c.isBusy)
            s.backend.onResult = nil
            await s.poll(at: 3.6)
            XCTAssertEqual(c.activeGhostText, "the art museum")
            XCTAssertEqual(c.activeDisplayedToken?.text, "the art museum")
            XCTAssertNil(c.lastErrorMessage)
            for time in [9.0, 301, 602] { await s.poll(at: time) }
            XCTAssertEqual(s.backend.requests.count, 1)
            XCTAssertEqual(c.requestCount, local ? 0 : 1)
            XCTAssertEqual(c.localModelRequestCount, local ? 1 : 0)
        }
    }

    @MainActor func testEmptyListDuringFinalReadAndNextPollCannotExposeOrLoseAReply() async {
        let s = RetryScenario(localModel: false)
        s.backend.onResult = { [chat = s.chat] in chat.emptyReads = 3 }
        await s.begin()
        XCTAssertNil(s.coordinator.activeDisplayedToken)
        await s.poll(at: 0.5)
        XCTAssertNil(s.coordinator.activeDisplayedToken)
        await s.poll(at: 6)
        XCTAssertEqual(s.coordinator.activeGhostText, "the art museum")
        XCTAssertEqual(s.cli.requests.count, 1)
    }

    @MainActor func testRecoveryRejectsChangedRowsAndStopsWhenTheEditorIsNoLongerEligible() async {
        enum Change: CaseIterable {
            case sent, replaced, changed, edited, away, denied, pressure, clear, escape, settings, refresh
        }
        for change in Change.allCases {
            let s = RetryScenario(localModel: false)
            let c = s.coordinator
            s.backend.onResult = { [chat = s.chat] in chat.unavailableReads = 2 }
            await s.begin()
            XCTAssertTrue(c.awaitingReplyVerification, "\(change)")
            s.backend.onResult = nil
            // A new request can run for a new input, but it cannot produce the old answer.
            s.backend.emptyOutput = true
            switch change {
            case .sent: s.chat.messages.append(.init("all set", author: .me, id: "sent"))
            case .replaced: s.chat.messages = [.init("Which museum should we visit?", author: .other, id: "replacement")]
            case .changed: s.chat.messages = [.init("Which gallery?", author: .other, id: "one")]
            case .edited: await c.handleFocusUpdate(s.snapshot("the art"))
            case .away: c.leaveForAnotherApp()
            case .denied: s.chat.denied = true
            case .pressure: c.releaseUnusedMemory()
            case .clear: c.clearMemory()
            case .escape: _ = await c.handleKeyEvent(.escape)
            case .settings: c.config.providerModel = "model-two"
            case .refresh: _ = await c.handleKeyEvent(.keyR(modifiers: .option))
            }
            await s.poll(at: 1)
            XCTAssertFalse(c.awaitingReplyVerification, "\(change)")
            XCTAssertNil(c.activeGhostText, "\(change)")
            XCTAssertNil(c.activeDisplayedToken, "\(change)")
            if change == .sent || change == .escape {
                await s.poll(at: 60)
                XCTAssertEqual(s.backend.requests.count, 1, "\(change)")
            }
        }
    }

    @MainActor func testTabRechecksTheConversationAfterRecoveringAReply() async throws {
        enum Change: CaseIterable { case unchanged, edited, incoming, sent, unavailable }
        for local in [false, true] {
            for change in Change.allCases {
                let s = RetryScenario(localModel: local)
                let c = s.coordinator
                s.backend.onResult = { [chat = s.chat] in chat.unavailableReads = 2 }
                await s.begin()
                XCTAssertNil(c.activeDisplayedToken)
                s.backend.onResult = nil
                await s.poll(at: 6)
                let token = try XCTUnwrap(c.activeDisplayedToken)
                XCTAssertEqual(token.text, "the art museum")
                // The list can change after the reply reappears but before the key reaches us.
                switch change {
                case .unchanged: break
                case .edited: s.chat.messages = [.init("What time should we leave?", author: .other, id: "one")]
                case .incoming: s.chat.messages.append(.init("How about the park?", author: .other, id: "two"))
                case .sent: s.chat.messages.append(.init("I already booked it", author: .me, id: "two"))
                case .unavailable: s.chat.unavailableReads = 3
                }
                let editor = ActiveChat()
                for _ in 0..<2 {
                    await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token, via: editor)
                    XCTAssertEqual(editor.inserted, change == .unchanged ? [token.text] : [], "\(change)")
                }
                XCTAssertEqual(s.backend.requests.count, 1)
            }
        }
    }

    @MainActor func testDraftRecoveryKeepsOnlyASuffixForTheSameDraft() async {
        for edited in [false, true] {
            let s = RetryScenario(localModel: true)
            let c = s.coordinator
            s.backend.onResult = { [chat = s.chat] in chat.unavailableReads = 1 }
            await s.begin("i could")
            XCTAssertTrue(c.awaitingReplyVerification)
            XCTAssertNil(c.activeDisplayedToken)
            s.backend.onResult = nil
            if edited {
                s.backend.emptyOutput = true
                await c.handleFocusUpdate(s.snapshot("i could go"))
            }
            await s.poll(at: 1)
            XCTAssertFalse(c.awaitingReplyVerification)
            if edited {
                XCTAssertNil(c.activeDisplayedToken)
            } else {
                XCTAssertEqual(c.activeGhostText, " go tomorrow")
                XCTAssertEqual(s.backend.requests.count, 1)
            }
        }
    }

    @MainActor func testPrivacyBoundaryDuringFinalReadCannotRestoreCompletedWork() async {
        for gaps in [1, 2] {
            let s = RetryScenario(localModel: false)
            let c = s.coordinator
            s.backend.onResult = { [chat = s.chat] in chat.unavailableReads = gaps }
            s.chat.onUnavailable = { [weak c] in c?.discardPreparedReplies() }
            await s.begin()
            XCTAssertFalse(c.awaitingReplyVerification)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertNil(c.currentBundle)
            XCTAssertNil(c.activeSnapshot)
            XCTAssertNil(c.contextSummary)
            s.chat.unavailableReads = 0
            s.backend.onResult = nil
            await s.poll(at: 1)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertEqual(s.backend.requests.count, 1)
            await s.begin()
            XCTAssertEqual(s.backend.requests.count, 2)
            XCTAssertNotNil(c.activeDisplayedToken)
        }
    }

    @MainActor func testDeniedCaptureDropsTheActiveChatDuringVerificationOrTab() async throws {
        for stage in ["initial", "final", "recovery", "tab"] {
            let s = RetryScenario(localModel: false)
            let c = s.coordinator
            if stage == "initial" { s.chat.denied = true }
            if stage == "final" { s.backend.onResult = { [chat = s.chat] in chat.denied = true } }
            if stage == "recovery" { s.backend.onResult = { [chat = s.chat] in chat.unavailableReads = 2 } }
            await s.begin()
            if stage == "recovery" {
                XCTAssertTrue(c.awaitingReplyVerification)
                s.chat.denied = true
                await s.poll(at: 1)
            }
            if stage == "tab" {
                let token = try XCTUnwrap(c.activeDisplayedToken)
                s.chat.denied = true
                let inserted = await c.acceptDisplayedSuggestion(token)
                XCTAssertFalse(inserted)
            }
            XCTAssertFalse(c.isBusy, stage)
            XCTAssertNil(c.activeSnapshot, stage)
            XCTAssertNil(c.currentBundle, stage)
            XCTAssertNil(c.contextSummary, stage)
            XCTAssertFalse(c.awaitingReplyVerification, stage)
            XCTAssertEqual(s.backend.requests.count, stage == "initial" ? 0 : 1, stage)
        }
    }

    @MainActor func testUnverifiableRepliesStillLimitRepeatedPaidRequestsAfterExpiry() async {
        let s = RetryScenario(localModel: false)
        s.backend.onResult = { [chat = s.chat] in chat.emptyReads = 2 }
        await s.begin()
        XCTAssertEqual(s.cli.requests.count, 1)
        await s.poll(at: 120)
        await assertStopped(s, attempts: 2)
        XCTAssertNil(s.coordinator.activeDisplayedToken)
        s.backend.onResult = nil
        await s.coordinator.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(s.cli.requests.count, 3)
        XCTAssertNotNil(s.coordinator.activeGhostText)
    }

    @MainActor func testFailedFinalReadDoesNotDelayANewTurnBeyondTheConfiguredInterval() async {
        for local in [false, true] {
            let s = RetryScenario(localModel: local)
            s.coordinator.config.minimumRequestIntervalSeconds = 2
            s.backend.onResult = { [chat = s.chat] in chat.unavailableReads = 2 }
            await s.begin()
            XCTAssertEqual(s.backend.requests.count, 1)
            s.backend.onResult = nil
            s.chat.messages.append(.init("Which day?", author: .other, id: "new"))
            await s.poll(at: 0.1)
            XCTAssertEqual(s.backend.requests.count, local ? 2 : 1)
            await s.poll(at: 2)
            XCTAssertEqual(s.backend.requests.count, 2)
            XCTAssertNotNil(s.coordinator.activeDisplayedToken)
            XCTAssertNil(s.coordinator.lastErrorMessage)
        }
    }

    @MainActor func testWaitingForThePageDoesNotRestartTheProviderInterval() async {
        let s = RetryScenario(localModel: false)
        s.coordinator.config.minimumRequestIntervalSeconds = 2
        s.backend.onResult = { [chat = s.chat] in chat.unavailableReads = 3 }
        await s.begin()
        XCTAssertTrue(s.coordinator.awaitingReplyVerification)
        s.backend.onResult = nil
        await s.poll(at: 1)
        XCTAssertTrue(s.coordinator.awaitingReplyVerification)
        await s.poll(at: 1.3)
        XCTAssertEqual(s.coordinator.activeGhostText, "the art museum")
        XCTAssertEqual(s.backend.requests.count, 1)
        s.chat.messages.append(.init("What time?", author: .other, id: "next"))
        await s.poll(at: 1.99)
        XCTAssertEqual(s.backend.requests.count, 1)
        await s.poll(at: 2)
        XCTAssertEqual(s.backend.requests.count, 2)
    }

    @MainActor func testRecoveryOnlyReopensRelevantFailuresAndNeverStartsWorkItself() async {
        for local in [false, true] {
            let error: any Error = local ? LocalModelFailure.unavailable : AutospeakError.codexNotAuthenticated("Sign in")
            let s = RetryScenario(localModel: local, error: error)
            let c = s.coordinator
            await s.begin()
            await assertStopped(s, attempts: 1)
            s.backend.error = nil
            if local {
                c.providerVerified(c.config, signedIn: true)
            } else {
                var stale = c.config
                stale.providerExecutable = "/fixture/other"
                c.providerVerified(stale, signedIn: true)
                c.providerVerified(c.config, signedIn: false)
                c.localModelVerified()
            }
            await s.poll(at: 1000)
            XCTAssertEqual(s.backend.requests.count, 1)
            XCTAssertNotNil(c.lastErrorMessage)
            if local { c.localModelVerified() } else { c.providerVerified(c.config, signedIn: true) }
            XCTAssertNil(c.lastErrorMessage)
            XCTAssertEqual(s.backend.requests.count, 1)
            await s.poll(at: 1001)
            XCTAssertEqual(s.backend.requests.count, 2)
            XCTAssertNotNil(c.activeGhostText)
        }
    }

    @MainActor func testSignInCheckCannotResetQuotaErrorsOrInvalidOutput() async {
        for error in [AutospeakError.codexFailed(exitCode: 1, stderr: "Usage limit reached."),
                      .invalidModelResponse("No suggestions")] {
            let s = RetryScenario(localModel: false, error: error)
            await s.begin()
            await s.poll(at: 5)
            let count = s.cli.requests.count
            s.cli.error = nil
            s.coordinator.providerVerified(s.coordinator.config, signedIn: true)
            await assertStopped(s, attempts: count)
        }
    }

    @MainActor func testSingleOCRSubstitutionDoesNotRenewRetryBudgetOrEraseFailure() async throws {
        let s = RetryScenario(localModel: false, error: CLIError.invalid)
        let c = s.coordinator
        let words = ["Which museum should we visit?", "Which museun should we visit?"]
        s.chat.screenText = words[0]
        await s.begin()
        let message = try XCTUnwrap(c.lastErrorMessage)
        s.chat.screenText = words[1]
        await s.poll(at: 5)
        XCTAssertEqual(s.cli.requests.count, 2)
        for index in 0..<6 {
            s.chat.screenText = words[index % 2]
            await s.poll(at: Double(index + 1) * 301)
            XCTAssertEqual(s.cli.requests.count, 2)
            XCTAssertEqual(c.status, .error(message))
        }
        s.cli.error = nil
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(s.cli.requests.count, 3)
        XCTAssertNotNil(c.activeGhostText)
        XCTAssertNil(c.lastErrorMessage)
        s.chat.screenText = "Can we visit the gallery on Sunday?"
        await s.poll(at: 2_000)
        XCTAssertEqual(s.cli.requests.count, 4)
    }
}
