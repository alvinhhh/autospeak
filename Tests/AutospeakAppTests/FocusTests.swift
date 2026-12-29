import XCTest
import AutospeakCore
@testable import AutospeakApp

final class FocusTests: XCTestCase {
    func testTickScheduleRetainsHeartbeatAcrossRepeatedScheduling() {
        var schedule = MenuTickSchedule()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: 1.5, nextPoll: nil))
        XCTAssertEqual(schedule.deadline, start.addingTimeInterval(1.5))
        XCTAssertFalse(schedule.update(now: start.addingTimeInterval(0.5), heartbeatInterval: 1.5,
                                       nextPoll: nil))
        XCTAssertFalse(schedule.update(now: start.addingTimeInterval(1), heartbeatInterval: 1.5,
                                       nextPoll: nil))
        XCTAssertEqual(schedule.deadline, start.addingTimeInterval(1.5))
    }

    func testTickScheduleRetainsEarlierPollAndDoesNotRearmAnUnchangedDeadline() {
        var schedule = MenuTickSchedule()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        let poll = start.addingTimeInterval(0.4)
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: 1.5, nextPoll: poll))
        XCTAssertFalse(schedule.update(now: start.addingTimeInterval(0.1), heartbeatInterval: 1.5,
                                       nextPoll: poll))
        XCTAssertEqual(schedule.fireDelay(now: start.addingTimeInterval(0.1))!, 0.3, accuracy: 0.000_001)
        let earlier = start.addingTimeInterval(0.2)
        XCTAssertTrue(schedule.update(now: start.addingTimeInterval(0.1), heartbeatInterval: 1.5,
                                      nextPoll: earlier))
        XCTAssertEqual(schedule.deadline, earlier)
    }

    func testTickScheduleReturnsRemainingDelayWithoutMovingItsDeadline() {
        var schedule = MenuTickSchedule()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: 1.5,
                                      nextPoll: start.addingTimeInterval(0.4)))
        XCTAssertEqual(schedule.fireDelay(now: start)!, 0.4, accuracy: 0.000_001)
        XCTAssertEqual(schedule.fireDelay(now: start.addingTimeInterval(0.25))!, 0.15,
                       accuracy: 0.000_001)
        XCTAssertEqual(schedule.fireDelay(now: start.addingTimeInterval(1)), 0.01)
        XCTAssertEqual(schedule.deadline, start.addingTimeInterval(0.4))
    }

    func testDelayedPollReplacesImmediateWakeupWithoutPostponingHeartbeat() {
        var schedule = MenuTickSchedule()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: 1.5, nextPoll: .distantPast))
        XCTAssertEqual(schedule.fireDelay(now: start), 0.01)
        let later = start.addingTimeInterval(0.05)
        XCTAssertTrue(schedule.update(now: later, heartbeatInterval: 1.5,
                                      nextPoll: start.addingTimeInterval(1)))
        XCTAssertEqual(schedule.fireDelay(now: later)!, 0.95, accuracy: 0.000_001)
        XCTAssertTrue(schedule.update(now: later, heartbeatInterval: 1.5, nextPoll: .distantFuture))
        XCTAssertEqual(schedule.deadline, start.addingTimeInterval(1.5))
    }

    func testOverduePollDoesNotKeepMovingItsMinimumWakeup() {
        var schedule = MenuTickSchedule()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: 1.5, nextPoll: .distantPast))
        XCTAssertFalse(schedule.update(now: start.addingTimeInterval(0.005), heartbeatInterval: 1.5,
                                       nextPoll: .distantPast))
    }

    func testTickScheduleCanShortenPermissionHeartbeat() {
        var schedule = MenuTickSchedule()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: 1.5, nextPoll: nil))
        let changed = start.addingTimeInterval(0.1)
        XCTAssertTrue(schedule.update(now: changed, heartbeatInterval: 0.6, nextPoll: nil))
        XCTAssertEqual(schedule.deadline, changed.addingTimeInterval(0.6))
        XCTAssertFalse(schedule.update(now: changed.addingTimeInterval(0.1), heartbeatInterval: 1.5,
                                       nextPoll: nil))
    }

    func testTickScheduleConsumesOneShotBeforeSchedulingTheNextHeartbeat() {
        var schedule = MenuTickSchedule()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: 1.5, nextPoll: nil))
        schedule.consume()
        XCTAssertNil(schedule.deadline)
        XCTAssertNil(schedule.fireDelay(now: start))
        let fired = start.addingTimeInterval(1.5)
        XCTAssertTrue(schedule.update(now: fired, heartbeatInterval: 1.5, nextPoll: nil))
        XCTAssertEqual(schedule.deadline, fired.addingTimeInterval(1.5))
    }

    func testSuspendedTickScheduleCancelsAndCanResumeAtTheNormalMinimumDelay() {
        var schedule = MenuTickSchedule()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: 1.5,
                                      nextPoll: start.addingTimeInterval(0.2)))
        XCTAssertTrue(schedule.update(now: start, heartbeatInterval: nil, nextPoll: .distantPast))
        XCTAssertNil(schedule.deadline)
        XCTAssertFalse(schedule.update(now: start, heartbeatInterval: nil, nextPoll: .distantPast))
        let resumed = start.addingTimeInterval(10)
        XCTAssertTrue(schedule.update(now: resumed, heartbeatInterval: 1.5, nextPoll: resumed))
        XCTAssertEqual(schedule.fireDelay(now: resumed), 0.01)
        XCTAssertTrue(schedule.update(now: resumed, heartbeatInterval: 1.5, nextPoll: nil))
        XCTAssertEqual(schedule.deadline, resumed.addingTimeInterval(1.5))
    }

    func testDraftPresentationCoalescesRapidEditsOnlyInTheSameEditor() {
        var timing = DraftPresentationTiming()
        let start = ContinuousClock.now
        let field = UUID()
        func observe(_ draft: String?, _ ms: Int, focus: UUID? = nil) {
            let s = FocusedComposerSnapshot(
                focusToken: focus ?? field, bundleIdentifier: "com.apple.MobileSMS", appName: "Messages",
                windowTitle: "Chat", windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
                inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
                caretFrameAX: CGRect(x: 150, y: 410, width: 0, height: 17),
                axRole: "AXTextField", isSecureField: false, isEmpty: draft == nil, draft: draft)
            timing.observe(s, now: start + .milliseconds(ms))
        }
        observe(nil, 0)
        observe("m", 10)
        XCTAssertNil(timing.deadline)
        observe("ma", 50)
        XCTAssertEqual(timing.deadline, start + .milliseconds(150))
        observe("may", 115)
        observe("ma", 155)
        XCTAssertEqual(timing.deadline, start + .milliseconds(255))
        observe("mar", 260)
        XCTAssertNil(timing.deadline)
        observe("ma", 300)
        observe(nil, 320)
        XCTAssertNil(timing.deadline)
        observe("h", 330)
        XCTAssertNil(timing.deadline)
        observe("hi", 350, focus: UUID())
        XCTAssertNil(timing.deadline)
        timing.observe(nil, now: start + .milliseconds(360))
        XCTAssertNil(timing.deadline)
    }

    func testLateWorkspaceDepartureCannotClearTheNewChat() {
        let discord = "com.hnc.Discord", messages = "com.apple.MobileSMS"
        func late(_ old: Int32, _ oldID: String?, _ front: Int32, _ frontID: String?,
                  _ tracked: Int32, _ trackedID: String) -> Bool {
            AccessibilityTracker.isLateDeactivation(
                departingPID: old, departingBundle: oldID, foregroundPID: front, foregroundBundle: frontID,
                trackedPID: tracked, trackedBundle: trackedID)
        }
        XCTAssertTrue(late(-1, discord, 77, messages, 77, messages))
        XCTAssertTrue(late(77, messages, -1, discord, 93, discord))
        XCTAssertTrue(late(54, discord, 93, discord, 93, discord))
        XCTAssertFalse(late(-1, discord, -1, discord, 93, discord))
        XCTAssertFalse(late(77, messages, 77, messages, 77, messages))
        XCTAssertFalse(late(-1, nil, 77, messages, 77, messages))
        XCTAssertFalse(late(-1, discord, 92, messages, 77, messages))
        XCTAssertFalse(late(82, discord, -1, nil, 77, messages))
        XCTAssertFalse(late(82, discord, -1, "other", 77, messages))
    }

    func testMessagesBubbleCanPreviewOnlyTheUniqueSiblingEditor() {
        var nodes: [[String: Any]] = [
            ["AXRole": "AXTextArea", "AXIdentifier": "CKBalloonTextView"],
            ["AXIdentifier": "TranscriptCollectionView"],
            ["AXChildren": [1, 3]],
            ["AXIdentifier": "MessageEntryView", "AXChildren": [4, 5]],
            ["AXRole": "AXButton"],
            ["AXRole": "AXTextField"]
        ]
        func find(_ path: [Int] = [0, 1, 2]) -> Int? {
            AccessibilityTracker.messagesPreview(path: path) { node, key in
                XCTAssertNotEqual(key, "AXValue")
                return nodes[node][key]
            }
        }
        XCTAssertEqual(find(), 5)
        XCTAssertNil(find([0, 2]))
        XCTAssertNil(find([0, 1]))
        nodes[4]["AXRole"] = "AXTextArea"
        XCTAssertNil(find())
        nodes[3]["AXChildren"] = [5]
        nodes[2]["AXChildren"] = [1, 3, 3]
        XCTAssertNil(find())
    }

    func testEqualGeometryRequiresUniqueTitleOrVerifiedWindowHit() {
        let matches: [(id: UInt32, name: String?)] = [(7, "one"), (9, "two")]
        func resolve(_ title: String, _ hit: UInt32?) -> UInt32? {
            AccessibilityTracker.chooseWindowID(matches: matches, title: title) { hit }
        }
        XCTAssertEqual(resolve("two", nil), 9)
        XCTAssertEqual(resolve("other", 7), 7)
        XCTAssertNil(resolve("other", 3))
        XCTAssertNil(resolve("other", nil))
    }

    func testUnresolvedWorkspacePIDRequiresMatchingFocusedBundle() {
        func matches(_ workspace: Int32, _ focused: Int32, _ bundle: String?) -> Bool {
            AccessibilityTracker.matchesFocusedProcess(workspacePID: workspace, focusedPID: focused, bundleID: "com.hnc.Discord", focusedBundleID: bundle)
        }
        XCTAssertTrue(matches(-1, 123, "com.hnc.Discord"))
        XCTAssertTrue(matches(123, 123, "com.hnc.Discord"))
        XCTAssertFalse(matches(456, 123, "com.hnc.Discord"))
        XCTAssertFalse(matches(-1, -1, "com.hnc.Discord"))
        XCTAssertFalse(matches(-1, 123, "com.google.Chrome"))
        XCTAssertFalse(matches(-1, 123, nil))
    }

    func testInstagramEmptyLineRequiresPlaceholderAndEmptyLineGroup() {
        var nodes: [[String: Any]] = [
            ["AXNumberOfCharacters": 1, "AXValue": "\n", "AXChildren": [1], "AXPlaceholderValue": "Message…"],
            ["AXValue": "", "AXRole": "AXGroup", "AXChildren": [Int]()]
        ]
        func empty(_ url: String = "https://www.instagram.com/direct/t/1") -> Bool {
            AccessibilityTracker.isEmptyEditor(0, bundleID: "com.google.Chrome", url: url, role: "AXTextArea",
                                               count: nodes[0]["AXNumberOfCharacters"] as? Int,
                                               placeholder: nodes[0]["AXPlaceholderValue"] as? String) { nodes[$0][$1] }
        }
        XCTAssertTrue(empty())
        XCTAssertFalse(empty("https://www.instagram.com/accounts/login"))
        nodes[1]["AXChildren"] = [2]
        XCTAssertFalse(empty())
        nodes[1]["AXChildren"] = [Int]()
        nodes[0]["AXValue"] = " "
        XCTAssertFalse(empty())
        nodes[0]["AXValue"] = "\n"
        nodes[0].removeValue(forKey: "AXPlaceholderValue")
        XCTAssertFalse(empty())
    }

    func testEmptySlateLineRequiresExactOriginValueAndTree() {
        var nodes: [[String: Any]] = [
            ["AXNumberOfCharacters": 2, "AXValue": "\u{feff}\n", "AXChildren": [1]],
            ["AXValue": "", "AXRole": "AXGroup", "AXChildren": [2]],
            ["AXRole": "AXStaticText", "AXValue": "\u{feff}"]
        ]
        func empty(_ bundle: String = "com.hnc.Discord", _ url: String = "https://discord.com/channels/@me/123") -> Bool {
            AccessibilityTracker.isEmptyEditor(0, bundleID: bundle, url: url, role: "AXTextArea",
                                               count: nodes[0]["AXNumberOfCharacters"] as? Int, placeholder: nil) { nodes[$0][$1] }
        }
        XCTAssertTrue(empty())
        XCTAssertFalse(empty("com.apple.MobileSMS"))
        XCTAssertFalse(empty("com.hnc.Discord", "file:///channels/123"))
        nodes[0]["AXValue"] = "hi"
        XCTAssertFalse(empty())
        nodes[0]["AXValue"] = "\u{feff}\n"
        nodes[1]["AXChildren"] = [2, 2]
        XCTAssertFalse(empty())
        nodes[1]["AXChildren"] = [2]
        nodes[2]["AXValue"] = "draft"
        XCTAssertFalse(empty())
        nodes[0] = [:]
        XCTAssertFalse(empty())
    }
}
