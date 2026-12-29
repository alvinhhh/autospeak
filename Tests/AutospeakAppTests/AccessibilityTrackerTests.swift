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
