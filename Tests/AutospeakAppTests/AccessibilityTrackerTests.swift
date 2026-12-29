import AppKit
import XCTest
import AutospeakCore
@testable import AutospeakApp

final class AccessibilityTrackerTests: XCTestCase {
    @MainActor private final class RefreshQueue {
        struct Entry {
            let deadline: Duration
            let action: @MainActor () -> Void
            var cancelled = false
            var delivered = false
        }

        private(set) var now: Duration = .zero
        private(set) var entries: [Entry] = []
        var wantsRefresh = false
        weak var source: AccessibilityTracker.RefreshSchedule?
        weak var transcriptSource: AccessibilityTracker.TranscriptSchedule?

        func enqueue(_ delay: Duration, _ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
            let index = entries.count
            entries.append(Entry(deadline: now + delay, action: action))
            return { [weak self] in self?.entries[index].cancelled = true }
        }

        func advance(by delay: Duration) {
            now += delay
            for index in entries.indices where !entries[index].delivered && entries[index].deadline <= now {
                entries[index].delivered = true
                if !entries[index].cancelled {
                    let action = entries[index].action
                    action()
                }
            }
        }

        // Deliberately deliver a cancelled callback to exercise stale work.
        func deliver(_ index: Int) {
            let action = entries[index].action
            action()
        }
    }

    @MainActor func testDesktopWatchInvalidatesChangedPixelsAndEverySpaceSwitchWhileTracking() {
        let system = NotificationCenter(), workspace = NotificationCenter()
        func display(_ scale: CGFloat, height: CGFloat = 900) -> DisplayDescriptor {
            .init(id: 3, appKitFrame: CGRect(x: 0, y: 0, width: 1400, height: height),
                  scaleFactor: scale, isPrimary: true)
        }
        var layout = [display(1)]
        var changes = [[DisplayDescriptor]]()
        let watch = AccessibilityTracker.DesktopWatch(system: system, workspace: workspace,
                                                       displays: { layout }, changed: { changes.append(layout) })
        func screensChanged() {
            system.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        func spaceChanged() {
            workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        }
        watch.start()
        watch.start()
        screensChanged()
        XCTAssertTrue(changes.isEmpty)
        layout = [display(2)]
        screensChanged()
        screensChanged()
        XCTAssertEqual(changes, [layout])
        layout = [display(2, height: 1100)]
        screensChanged()
        XCTAssertEqual(changes.last, layout)
        XCTAssertEqual(changes.count, 2)
        spaceChanged()
        spaceChanged()
        XCTAssertEqual(changes.count, 4)
        watch.stop()
        layout = [display(1)]
        screensChanged()
        spaceChanged()
        XCTAssertEqual(changes.count, 4)
        watch.start()
        screensChanged()
        XCTAssertEqual(changes.count, 4)
        spaceChanged()
        XCTAssertEqual(changes.count, 5)
        watch.stop()
    }

    @MainActor private func transcriptReads(hints: [Int], through end: Int, legacy: Bool = false) -> [Duration] {
        let queue = RefreshQueue()
        var reads: [Duration] = []
        var nextCheck: Duration = .zero
        let old = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) {
            reads.append(queue.now)
            nextCheck = queue.now + .milliseconds(400)
        }
        let current = AccessibilityTracker.TranscriptSchedule(enqueue: queue.enqueue, now: { queue.now },
                                                              shouldRefresh: { true }) {
            reads.append(queue.now)
        }
        let hints = Set(hints)
        for time in 0...end {
            if time > 0 { queue.advance(by: .milliseconds(1)) }
            if hints.contains(time) {
                if legacy { old.schedule(after: max(.milliseconds(50), nextCheck - queue.now)) }
                else { current.schedule() }
            }
        }
        return reads
    }

    @MainActor func testOnlyFirstTranscriptHintAddsOneSettlingCheckInAQuietChat() {
        let hints = [0, 1_000, 2_000]
        XCTAssertEqual(transcriptReads(hints: hints, through: 3_000),
                       [.milliseconds(16), .milliseconds(116), .milliseconds(1_050), .milliseconds(2_050)])
        XCTAssertEqual(transcriptReads(hints: hints, through: 3_000, legacy: true),
                       [.milliseconds(50), .milliseconds(1_050), .milliseconds(2_050)])
    }

    @MainActor func testNoisyTranscriptStreamAddsOnlyOneInitialReadAndKeepsSteadyThrottle() {
        let hints = Array(stride(from: 0, to: 10_000, by: 5))
        let current = transcriptReads(hints: hints, through: 10_000)
        let old = transcriptReads(hints: hints, through: 10_000, legacy: true)
        XCTAssertEqual(Array(current.prefix(3)), [.milliseconds(16), .milliseconds(116), .milliseconds(516)])
        XCTAssertEqual(Array(old.prefix(2)), [.milliseconds(50), .milliseconds(450)])
        XCTAssertEqual(old.count, 25)
        XCTAssertEqual(current.count, old.count + 1)
        XCTAssertTrue(zip(current.dropFirst(), current.dropFirst(2)).allSatisfy {
            $0.1 - $0.0 == .milliseconds(400)
        })
    }

    @MainActor func testGenuinelySpacedTranscriptHintsEachReceiveOneRead() {
        let hints = [0, 80, 600, 1_200]
        XCTAssertEqual(transcriptReads(hints: hints, through: 2_000),
                       [.milliseconds(16), .milliseconds(116), .milliseconds(650), .milliseconds(1_250)])
        XCTAssertEqual(transcriptReads(hints: hints, through: 2_000, legacy: true),
                       [.milliseconds(50), .milliseconds(450), .milliseconds(850), .milliseconds(1_250)])
    }

    @MainActor func testLoneInitialHintCatchesContentPublishedAfterTheFirstFrame() {
        let queue = RefreshQueue()
        var observations: [Bool] = []
        let schedule = AccessibilityTracker.TranscriptSchedule(enqueue: queue.enqueue, now: { queue.now },
                                                               shouldRefresh: { true }) {
            observations.append(queue.now >= .milliseconds(30))
        }
        schedule.schedule()
        queue.advance(by: .milliseconds(16))
        XCTAssertEqual(observations, [false])
        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertEqual(queue.entries[1].deadline, .milliseconds(116))
        queue.advance(by: .milliseconds(100))
        XCTAssertEqual(observations, [false, true])
        queue.advance(by: .seconds(10))
        XCTAssertEqual(observations.count, 2)
        XCTAssertEqual(queue.entries.count, 2)
    }

    @MainActor func testTranscriptPolicySkipsIdleWorkAndRechecksDemandBeforeSettling() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.TranscriptSchedule(enqueue: queue.enqueue, now: { queue.now },
                                                               shouldRefresh: { queue.wantsRefresh }) {
            reads += 1
        }
        for _ in 0..<100 {
            schedule.schedule()
            queue.advance(by: .milliseconds(400))
        }
        XCTAssertTrue(queue.entries.isEmpty)
        queue.wantsRefresh = true
        schedule.schedule()
        schedule.schedule()
        queue.wantsRefresh = false
        queue.advance(by: .milliseconds(16))
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(queue.entries.count, 1)

        queue.wantsRefresh = true
        schedule.schedule()
        schedule.schedule()
        queue.advance(by: .milliseconds(16))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(queue.entries.count, 3)
        queue.wantsRefresh = false
        queue.advance(by: .milliseconds(100))
        XCTAssertEqual(reads, 1)
        queue.advance(by: .seconds(10))
        XCTAssertEqual(queue.entries.count, 3)
    }

    @MainActor func testTranscriptCancellationPreservesBudgetUntilEditorReset() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.TranscriptSchedule(enqueue: queue.enqueue, now: { queue.now },
                                                               shouldRefresh: { true }) { reads += 1 }
        schedule.schedule()
        queue.advance(by: .milliseconds(16))
        schedule.schedule()
        queue.advance(by: .milliseconds(100))
        XCTAssertEqual(reads, 2)

        schedule.schedule()
        for _ in 0..<4 {
            queue.advance(by: .milliseconds(20))
            schedule.cancel()
            schedule.schedule()
            XCTAssertEqual(queue.entries.last?.deadline, .milliseconds(516))
        }
        for index in 2..<6 { queue.deliver(index) }
        XCTAssertEqual(reads, 2)
        queue.advance(by: .milliseconds(319))
        XCTAssertEqual(reads, 2)
        queue.advance(by: .milliseconds(1))
        XCTAssertEqual(reads, 3)

        schedule.schedule()
        let stale = queue.entries.count - 1
        schedule.reset()
        schedule.schedule()
        XCTAssertEqual(queue.entries.last?.deadline, .milliseconds(532))
        queue.deliver(stale)
        queue.advance(by: .milliseconds(16))
        XCTAssertEqual(reads, 4)
    }

    @MainActor func testCancelledFirstTranscriptHintCannotConsumeReplacementCheck() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.TranscriptSchedule(enqueue: queue.enqueue, now: { queue.now },
                                                               shouldRefresh: { true }) { reads += 1 }
        schedule.schedule()
        queue.advance(by: .milliseconds(5))
        schedule.cancel()
        schedule.schedule()
        XCTAssertTrue(queue.entries[0].cancelled)
        queue.deliver(0)
        queue.advance(by: .milliseconds(11))
        XCTAssertEqual(reads, 0)
        queue.advance(by: .milliseconds(5))
        XCTAssertEqual(reads, 1)
        queue.advance(by: .seconds(1))
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(queue.entries.count, 3)
    }

    @MainActor func testTranscriptReadCancellationDoesNotResurrectCoalescedHints() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.TranscriptSchedule(enqueue: queue.enqueue, now: { queue.now },
                                                               shouldRefresh: { true }) {
            reads += 1
            queue.transcriptSource?.cancel()
        }
        queue.transcriptSource = schedule
        schedule.schedule()
        schedule.schedule()
        queue.advance(by: .milliseconds(16))
        queue.advance(by: .seconds(1))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(queue.entries.count, 1)
    }

    @MainActor func testTranscriptReadReentrancyKeepsOnlyTheCurrentEditorsPendingCheck() {
        for reset in [false, true] {
            let queue = RefreshQueue()
            var reads = 0
            let schedule = AccessibilityTracker.TranscriptSchedule(enqueue: queue.enqueue, now: { queue.now },
                                                                   shouldRefresh: { true }) {
                reads += 1
                if reads == 1 {
                    if reset { queue.transcriptSource?.reset() }
                    queue.transcriptSource?.schedule()
                }
            }
            queue.transcriptSource = schedule
            schedule.schedule()
            schedule.schedule()
            queue.advance(by: .milliseconds(16))
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(queue.entries.count, 2)
            XCTAssertEqual(queue.entries[1].deadline, .milliseconds(reset ? 32 : 116))
            queue.deliver(0)
            queue.advance(by: .milliseconds(reset ? 16 : 100))
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(queue.entries.count, reset ? 3 : 2)
            queue.advance(by: .seconds(1))
            XCTAssertEqual(reads, reset ? 3 : 2)
        }
    }

    @MainActor func testSettlingReadDeliveredReentrantlyDoesNotCreateAThirdRead() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.TranscriptSchedule(enqueue: queue.enqueue, now: { queue.now },
                                                               shouldRefresh: { true }) {
            reads += 1
            if reads == 1 {
                queue.transcriptSource?.schedule()
                queue.advance(by: .milliseconds(100))
            }
        }
        queue.transcriptSource = schedule
        schedule.schedule()
        schedule.schedule()
        queue.advance(by: .milliseconds(16))
        XCTAssertEqual(reads, 2)
        queue.advance(by: .seconds(1))
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(queue.entries.count, 2)
    }

    @MainActor func testTranscriptHintsSkipIdleWorkAndRecheckDemandAtDelivery() {
        let queue = RefreshQueue()
        var callbacks = 0
        let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue, shouldRefresh: { queue.wantsRefresh }) {
            callbacks += 1
        }
        for _ in 0..<100 {
            schedule.schedule(after: .milliseconds(50))
            queue.advance(by: .milliseconds(400))
        }
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(callbacks, 0)

        queue.wantsRefresh = true
        schedule.schedule(after: .milliseconds(50))
        schedule.schedule(after: .milliseconds(50))
        XCTAssertEqual(queue.entries.count, 1)
        queue.wantsRefresh = false
        queue.advance(by: .milliseconds(50))
        XCTAssertEqual(callbacks, 0)

        queue.wantsRefresh = true
        schedule.schedule(after: .milliseconds(50))
        queue.advance(by: .milliseconds(49))
        XCTAssertEqual(callbacks, 0)
        queue.advance(by: .milliseconds(1))
        XCTAssertEqual(callbacks, 1)
    }

    @MainActor func testCancelledTranscriptHintCannotConsumeNextComposersCheck() {
        let queue = RefreshQueue()
        var callbacks = 0
        let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) { callbacks += 1 }
        schedule.schedule(after: .milliseconds(400))
        schedule.cancel()
        XCTAssertTrue(queue.entries[0].cancelled)
        schedule.schedule(after: .milliseconds(50))
        queue.deliver(0)
        XCTAssertEqual(callbacks, 0)
        queue.advance(by: .milliseconds(50))
        XCTAssertEqual(callbacks, 1)
        queue.advance(by: .milliseconds(350))
        XCTAssertEqual(callbacks, 1)
    }

    @MainActor func testRefreshEventsCoalesceAtFirstEightMillisecondDeadline() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) { reads += 1 }

        schedule.schedule()
        queue.advance(by: .milliseconds(3))
        schedule.schedule()
        queue.advance(by: .milliseconds(4))
        schedule.schedule()
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(queue.entries.count, 1)
        XCTAssertEqual(queue.entries[0].deadline, .milliseconds(8))

        queue.advance(by: .milliseconds(1))
        XCTAssertEqual(reads, 1)
        schedule.schedule()
        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertEqual(queue.entries[1].deadline, .milliseconds(16))
        queue.advance(by: .milliseconds(8))
        XCTAssertEqual(reads, 2)
    }

    @MainActor func testImmediateRefreshConsumesQueuedEventAndAcceptsLaterEvents() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) { reads += 1 }

        schedule.schedule()
        queue.advance(by: .milliseconds(3))
        schedule.refresh()
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(queue.entries[0].cancelled)

        schedule.schedule()
        queue.deliver(0)
        schedule.schedule()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertFalse(queue.entries[1].cancelled)
        queue.advance(by: .milliseconds(5))
        XCTAssertEqual(reads, 1)
        queue.advance(by: .milliseconds(3))
        XCTAssertEqual(reads, 2)
    }

    @MainActor func testEventDuringImmediateReadKeepsItsOwnPendingRefresh() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) {
            reads += 1
            if reads == 1 {
                queue.source?.schedule()
                queue.advance(by: .milliseconds(4))
                queue.source?.schedule()
            }
        }
        queue.source = schedule

        schedule.schedule()
        schedule.refresh()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertTrue(queue.entries[0].cancelled)
        XCTAssertEqual(queue.entries[1].deadline, .milliseconds(8))

        queue.deliver(0)
        schedule.schedule()
        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertFalse(queue.entries[1].cancelled)
        queue.advance(by: .milliseconds(4))
        XCTAssertEqual(reads, 2)
    }

    @MainActor func testInterruptedProbeCannotReplaceOrCancelTheNewForegroundApp() {
        for fails in [false, true] {
            let queue = RefreshQueue()
            var reads = 0
            let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) { reads += 1 }
            let result = schedule.probe { () throws -> Int? in
                // Activation cancels the old window's work and queues the next read.
                schedule.cancel()
                schedule.schedule()
                if fails { throw AutospeakError.captureUnavailable("Interrupted") }
                return 1
            }
            XCTAssertNil(result)
            queue.advance(by: .milliseconds(8))
            XCTAssertEqual(reads, 1)
        }
    }

    @MainActor func testReentrantRefreshSupersedesEvenASuccessfulOlderProbe() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) { reads += 1 }
        for immediate in [false, true] {
            let stale = schedule.probe { () -> Int? in
                if immediate { schedule.refresh() }
                else {
                    schedule.schedule()
                    queue.advance(by: .milliseconds(8))
                }
                return 1
            }
            XCTAssertNil(stale)
        }
        XCTAssertEqual(reads, 2)
    }

    @MainActor func testFailedProbeDiscardsPendingHintsOnlyFromTheUnresponsiveApp() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) { reads += 1 }
        let failed = schedule.probe { () throws -> Int? in
            schedule.schedule()
            throw AutospeakError.captureUnavailable("Interrupted")
        }
        XCTAssertEqual(failed?.failed, true)
        XCTAssertNil(failed?.value)
        queue.advance(by: .milliseconds(8))
        XCTAssertEqual(reads, 0)
        let recovered = schedule.probe {
            schedule.schedule()
            return 2
        }
        XCTAssertEqual(recovered?.failed, false)
        XCTAssertEqual(recovered?.value, 2)
        queue.advance(by: .milliseconds(8))
        XCTAssertEqual(reads, 1)
    }

    @MainActor func testCancelledRefreshCannotClearNewWorkOrPreventImmediateRefresh() {
        let queue = RefreshQueue()
        var reads = 0
        let schedule = AccessibilityTracker.RefreshSchedule(enqueue: queue.enqueue) { reads += 1 }

        schedule.schedule()
        schedule.cancel()
        schedule.schedule()
        queue.deliver(0)
        schedule.schedule()
        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(queue.entries[1].cancelled)

        schedule.cancel()
        queue.deliver(1)
        XCTAssertEqual(reads, 0)
        schedule.refresh()
        XCTAssertEqual(reads, 1)
        schedule.schedule()
        queue.advance(by: .milliseconds(8))
        XCTAssertEqual(reads, 2)
    }

    private func path(_ role: String, identifiers: [String?]) -> AccessibilityTracker.EditorPath {
        var path = AccessibilityTracker.EditorPath()
        for (depth, identifier) in identifiers.enumerated() {
            path.visit(depth: depth, role: depth == 0 ? role : "AXGroup", identifier: identifier)
        }
        return path
    }

    func testNavigationGroupWithMessageLabelAndEmptyValueIsNeverAnEditor() {
        let navigation = ["AXRole": "AXGroup", "AXDescription": "Message", "AXValue": ""]
        let role = navigation["AXRole"]!
        let group = path(role, identifiers: [nil, nil])
        XCTAssertFalse(group.allowsEditor(role: role, isMessages: false))
        XCTAssertFalse(group.allowsEditor(role: "AXTextArea", isMessages: false))
        for count: Int? in [nil, 0] {
            let empty = AccessibilityTracker.isEmptyEditor(
                navigation, bundleID: "com.hnc.Discord", url: "https://discord.com/channels/@me/42",
                role: role, count: count, placeholder: navigation["AXDescription"]
            ) { node, key in
                XCTFail("Unexpected read of \(key) on a navigation group")
                return node[key]
            }
            XCTAssertFalse(empty)
        }
    }

    func testDiscordEditorsInsidePreviousMessagesAreNotNewComposers() {
        for role in ["AXTextArea", "AXTextField"] {
            for row in ["chat-messages-42-1234567890123456789", "message-content-1234567890123456789"] {
                let old = path(role, identifiers: [nil, nil, row, "chat-messages"])
                XCTAssertFalse(old.allowsEditor(role: role, isMessages: false), row)
            }
            let composer = path(role, identifiers: ["message-content-editor", nil, "chat-messages-42", "app-mount"])
            XCTAssertTrue(composer.allowsEditor(role: role, isMessages: false))
        }
    }

    func testConflictingDocumentAddressesSuspendEditorEligibility() throws {
        let missing = NSNull()
        func address(_ lhs: Any, _ rhs: Any) -> AccessibilityTracker.DocumentAddress {
            AccessibilityTracker.documentAddress(lhs, rhs, config: .init())
        }
        for current in ["https://www.instagram.com/direct/t/42/", "https://discord.com/channels/@me/42"] {
            let url = try XCTUnwrap(URL(string: current))
            let other = current.replacingOccurrences(of: "42", with: "77")
            let escaped = current.replacingOccurrences(of: "42", with: "%34%32")
            XCTAssertEqual(address(current, missing), .resolved(current))
            XCTAssertEqual(address(missing, url), .resolved(current))
            XCTAssertEqual(address(url, current), .resolved(current))
            XCTAssertEqual(address(current, other), .conflict)
            XCTAssertEqual(address(other, url), .conflict)
            XCTAssertEqual(address(current, escaped), .resolved(current))
            var config = AutospeakConfig()
            config.excludedTitleKeywords = ["%34%32"]
            XCTAssertEqual(AccessibilityTracker.documentAddress(current, escaped, config: config), .conflict)
        }
        XCTAssertEqual(address(missing, missing), .resolved(nil))
    }

    func testEquivalentAddressesKeepCaseSensitiveConversationIdentity() {
        let root = "https://www.instagram.com/direct/t/"
        let route = root + "MyChat"
        XCTAssertTrue(AccessibilityTracker.sameDocument(route, root + "My%43hat/"))
        XCTAssertTrue(AccessibilityTracker.allowsEmbeddedDocument(route + "/", in: route, config: .init()))
        for other in [root + "mychat", root + "MyChat//", root + "My%2FChat", root + "MyChat?label=Foo",
                      route + "#1", root + "one/../MyChat", "https://user@www.instagram.com/direct/t/MyChat"] {
            XCTAssertFalse(AccessibilityTracker.sameDocument(route, other), other)
        }
        XCTAssertFalse(AccessibilityTracker.sameDocument(route + "?q=A", route + "?q=a"))
        XCTAssertFalse(AccessibilityTracker.sameDocument(route + "#A", route + "#a"))
    }

    func testEmbeddedEditorsCannotInheritTheOuterConversation() {
        let direct = "https://www.instagram.com/direct/t/42/"
        let discord = "https://discord.com/channels/@me/42"
        for outer in [direct, discord] {
            XCTAssertTrue(AccessibilityTracker.allowsEmbeddedDocument(outer, in: outer, config: .init()))
            for inner in [outer.replacingOccurrences(of: "42", with: "77"), "about:blank",
                          "https://www.instagram.com/p/post/", "https://discord.com/profile",
                          "https://chat.example.org/", outer + "?page=other"] {
                XCTAssertFalse(AccessibilityTracker.allowsEmbeddedDocument(inner, in: outer, config: .init()), inner)
            }
        }
        let chat = "https://chat.example.org/"
        var config = AutospeakConfig()
        config.allowedBrowserChatHosts = ["chat.example.org"]
        config.excludedTitleKeywords = ["hidden conversation"]
        XCTAssertTrue(AccessibilityTracker.allowsEmbeddedDocument(chat + "messages", in: chat, config: config))
        XCTAssertFalse(AccessibilityTracker.allowsEmbeddedDocument(chat + "hidden%20conversation", in: chat, config: config))
        XCTAssertFalse(AccessibilityTracker.allowsEmbeddedDocument(chat + "a/%2E%2E/b", in: chat, config: config))
        XCTAssertFalse(AccessibilityTracker.allowsEmbeddedDocument(direct, in: chat, config: config))
    }

    func testChangedWindowTitleBlocksTheDraftEvenWhenTheAddressIsUnchanged() {
        for target in [editor(webArea: nil), editor()] {
            var reads = 0
            XCTAssertNil(target.readField(windowTitle: "Excluded group", checking: { _ in .resolved(route) }) { _ in
                reads += 1
                return "draft"
            })
            XCTAssertEqual(reads, 0)
        }
    }

    func testNativeWindowAddressMustStillMatchBeforeReadingDraft() {
        let native = editor(webArea: nil)
        var nativeReads = 0
        for change in [AccessibilityTracker.DocumentAddress.conflict, .resolved(nil), .resolved(route + "7")] {
            XCTAssertNil(native.readField(windowTitle: native.windowTitle, checking: { node in
                XCTAssertEqual(node, native.window)
                return change
            }) { _ in nativeReads += 1; return true })
        }
        XCTAssertEqual(nativeReads, 0)
        XCTAssertEqual(native.readField(windowTitle: native.windowTitle, checking: { _ in .resolved(route) }) { $0 }, native.field)

        let noURL = AccessibilityTracker.EditorIdentity(application: 1, processID: 10, window: 2, windowID: 20,
                                                        webArea: nil, field: 5, parent: 4, role: "AXTextArea",
                                                        windowTitle: "Messages", url: nil)
        XCTAssertEqual(noURL.readField(windowTitle: noURL.windowTitle, checking: { _ in .resolved(nil) }) { $0 }, noURL.field)
        XCTAssertNil(noURL.readField(windowTitle: noURL.windowTitle, checking: { _ in .conflict }) { $0 })
        XCTAssertNil(noURL.readField(windowTitle: noURL.windowTitle, checking: { _ in .resolved(route) }) { $0 })
    }

    func testEmbeddedEditorMustKeepTheSameDocumentsThroughRevalidation() {
        var target = editor()
        target.embedded = [.init(element: 9, url: route), .init(element: 11, url: route)]
        var reads = 0
        let address = AccessibilityTracker.DocumentAddress.resolved(route)
        for changed in [3, 9, 11] {
            for current in [AccessibilityTracker.DocumentAddress.conflict, .resolved(nil), .resolved(route + "7")] {
                XCTAssertNil(target.readField(windowTitle: target.windowTitle, checking: { $0 == changed ? current : address }) { field in
                    reads += 1
                    return field
                })
            }
        }
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(target.readField(windowTitle: target.windowTitle, checking: { _ in address }) { $0 }, target.field)
        let previous = (editor: target, token: UUID())
        target.embedded[0] = .init(element: 12, url: route)
        XCTAssertNil(target.focusToken(reusing: previous, focused: target.field,
                                       verifying: snapshot(token: previous.token, hasKeyboardFocus: true)))
    }

    func testMessagesRequiresDirectEntryParentAndRejectsTranscriptControls() {
        for role in ["AXTextField", "AXTextArea"] {
            func accepts(_ identifiers: [String?]) -> Bool {
                path(role, identifiers: identifiers).allowsEditor(role: role, isMessages: true)
            }
            XCTAssertTrue(accepts([nil, "MessageEntryView", nil]))
            XCTAssertFalse(accepts([nil, nil, nil]))
            XCTAssertFalse(accepts([nil, "OtherView", "MessageEntryView"]))
            XCTAssertFalse(accepts(["MessageEntryView", nil]))
            XCTAssertFalse(accepts(["CKBalloonTextView", "TranscriptCollectionView", nil]))
            XCTAssertFalse(accepts(["CKBalloonTextView", "MessageEntryView", nil]))
            XCTAssertFalse(accepts([nil, "MessageEntryView", "TranscriptCollectionView", nil]))
            XCTAssertFalse(accepts([nil, "MessageEntryView", "CKConversationListCollectionView"]))
            XCTAssertTrue(path(role, identifiers: [nil, nil]).allowsEditor(role: role, isMessages: false))
        }
    }

    func testBubblePreviewUsesTheVerifiedTranscriptParentWithoutRereadingTheBubble() {
        let bubble = path("AXTextArea", identifiers: ["CKBalloonTextView", nil, "TranscriptCollectionView", nil])
        XCTAssertTrue(bubble.isBubble)
        let nodes: [[String: Any]] = [
            [:], [:], ["AXIdentifier": "TranscriptCollectionView"], ["AXChildren": [2, 4]],
            ["AXIdentifier": "MessageEntryView", "AXChildren": [5]], ["AXRole": "AXTextArea"]
        ]
        let preview = AccessibilityTracker.messagesPreview(path: [0, 1, 2, 3], transcriptIndex: bubble.transcriptIndex) { node, key in
            XCTAssertGreaterThanOrEqual(node, 2)
            XCTAssertNotEqual(key, "AXValue")
            return nodes[node][key]
        }
        XCTAssertEqual(preview, 5)
    }

    func testGenuineEditorsKeepTheirEmptyValuesAndPositiveComposerLabels() {
        let cases: [(SupportedChatApp, String, String?, String, String, String?)] = [
            (.messages, "com.apple.MobileSMS", nil, "AXTextField", "iMessage", "MessageEntryView"),
            (.messages, "com.apple.MobileSMS", nil, "AXTextArea", "Text Message", "MessageEntryView"),
            (.discord, "com.hnc.Discord", "https://discord.com/channels/@me/42", "AXTextArea", "Message @Sam", nil),
            (.instagram, "com.google.Chrome", "https://www.instagram.com/direct/t/42/", "AXTextArea", "Message…", nil)
        ]
        for (app, bundle, url, role, label, parent) in cases {
            let editor = path(role, identifiers: [nil, parent, nil])
            XCTAssertTrue(editor.allowsEditor(role: role, isMessages: app == .messages))
            XCTAssertEqual(PrivacyGuard().evaluateEligibility(
                bundleIdentifier: bundle, windowTitle: "Chat", browserURL: url, isPrivateWindow: false,
                axRole: role, axSubrole: nil, axDescription: nil, placeholderValue: label,
                isSecureField: false, config: AutospeakConfig()), .allow(app))
            for count: Int? in [nil, 0] {
                func empty(_ value: String?) -> Bool {
                    AccessibilityTracker.isEmptyEditor(
                        0, bundleID: bundle, url: url, role: role, count: count, placeholder: label
                    ) { _, key in
                        XCTAssertEqual(key, "AXValue")
                        return value
                    }
                }
                XCTAssertTrue(empty(""))
                XCTAssertFalse(empty("draft"))
                XCTAssertEqual(empty(nil), count == 0)
            }
        }
    }

    private let route = "https://discord.com/channels/@me/42"

    private func editor(pid: Int32 = 10, window: Int = 2, windowID: UInt32 = 20,
                        webArea: Int? = 3, parent: Int = 4, field: Int = 5,
                        role: String = "AXTextArea", title: String = "Chat", url: String? = nil)
        -> AccessibilityTracker.EditorIdentity<Int> {
        .init(application: 1, processID: pid, window: window, windowID: windowID,
              webArea: webArea, field: field, parent: parent, role: role, windowTitle: title, url: url ?? route)
    }

    private func snapshot(token: UUID, hasKeyboardFocus: Bool) -> FocusedComposerSnapshot {
        FocusedComposerSnapshot(
            focusToken: token, bundleIdentifier: "com.hnc.Discord", appName: "Discord",
            windowTitle: "Chat", browserURL: route, windowID: 20, windowFrameAX: .zero, inputFrameAX: .zero,
            axRole: "AXTextArea", isSecureField: false, isEmpty: true, hasKeyboardFocus: hasKeyboardFocus,
            placeholderValue: "Message", processID: 10)
    }

    func testFocusingPreviewKeepsTokenButCannotSatisfyPendingReadOfOtherFocus() {
        let target = editor()
        let token = UUID()
        let previous = (editor: target, token: token)
        let preview = snapshot(token: token, hasKeyboardFocus: false)
        let typing = snapshot(token: token, hasKeyboardFocus: true)
        XCTAssertEqual(target.focusToken(reusing: previous, focused: 8, verifying: preview), token)
        XCTAssertEqual(target.focusToken(reusing: previous, focused: 5, verifying: nil), token)
        XCTAssertEqual(target.focusToken(reusing: previous, focused: 5, verifying: typing), token)
        XCTAssertNil(target.focusToken(reusing: previous, focused: 5, verifying: preview))
        XCTAssertNil(target.focusToken(reusing: previous, focused: 8, verifying: typing))
        XCTAssertNil(target.focusToken(reusing: nil, focused: 5, verifying: typing))
        XCTAssertNil(target.focusToken(reusing: (target, UUID()), focused: 5, verifying: typing))
    }

    func testReusedFieldCannotCarryIdentityAcrossConversationChanges() throws {
        let initial = editor()
        let token = UUID()
        let expected = snapshot(token: token, hasKeyboardFocus: true)
        for changed in [
            editor(pid: 11), editor(window: 9), editor(windowID: 21), editor(webArea: 9),
            editor(parent: 9), editor(field: 9), editor(role: "AXTextField"),
            editor(title: "Other"), editor(url: "https://discord.com/channels/@me/43")
        ] {
            let previous = (editor: initial, token: token)
            XCTAssertNil(changed.focusToken(reusing: previous, focused: changed.field, verifying: expected))
            let fresh = try XCTUnwrap(changed.focusToken(reusing: previous, focused: changed.field, verifying: nil))
            XCTAssertNotEqual(fresh, token)
        }
    }

    func testCachedAnchorRejectsChangedEditorOrRoute() {
        let initial = editor()
        XCTAssertTrue(initial.matchesContext(parent: 4, role: "AXTextArea", windowTitle: "Chat", url: route))
        XCTAssertFalse(initial.matchesContext(parent: 9, role: "AXTextArea", windowTitle: "Chat", url: route))
        XCTAssertFalse(initial.matchesContext(parent: 4, role: "AXGroup", windowTitle: "Chat", url: route))
        XCTAssertFalse(initial.matchesContext(parent: 4, role: "AXTextArea", windowTitle: "Other", url: route))
        XCTAssertFalse(initial.matchesContext(parent: 4, role: "AXTextArea", windowTitle: "Chat", url: nil))
        XCTAssertFalse(initial.matchesContext(parent: 4, role: "AXTextArea", windowTitle: "Chat", url: route + "0"))
    }

    func testReadRequiresSameFocusedElementWindowAndApplicationAtCompletion() {
        var application: Int? = 1
        var focus: (element: Int, window: Int)? = (2, 3)
        func stillCurrent() -> Bool {
            AccessibilityTracker.focusIsCurrent(
                application: 1, focused: 2, window: 3,
                readFocus: { root in
                    XCTAssertEqual(root, 1)
                    return focus
                },
                readApplication: { application })
        }
        XCTAssertTrue(stillCurrent())
        focus = (4, 3)
        XCTAssertFalse(stillCurrent())
        focus = (2, 4)
        XCTAssertFalse(stillCurrent())
        focus = nil
        XCTAssertFalse(stillCurrent())
        focus = (2, 3)
        application = 4
        XCTAssertFalse(stillCurrent())
        application = nil
        XCTAssertFalse(stillCurrent())
    }
}
