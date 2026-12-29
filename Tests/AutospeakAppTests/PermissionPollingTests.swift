import XCTest
@testable import AutospeakApp

final class PermissionPollingTests: XCTestCase {
    private typealias WindowState = (isVisible: Bool, isMiniaturized: Bool)
    private let visible: WindowState = (true, false)
    private let minimized: WindowState = (true, true)
    private let hidden: WindowState = (false, false)

    private func needsPolling(_ windows: [WindowState], enabled: Bool = false, missing: Bool = true) -> Bool {
        MenuTickSchedule.needsPermissionPolling(permissionsMissing: missing, enabled: enabled, windows: windows)
    }

    private func chat(inline: Bool = false, active: Bool = true, eligible: Bool = true,
                      busy: Bool = false, details: Bool = false, temporary: Bool = false,
                      checking: Bool = false) -> MenuTickSchedule.ChatDemand {
        .init(hasActiveSnapshot: active, canSuggestInline: eligible, needsInlineCheck: inline,
              busy: busy, detailsOpen: details, temporaryReply: temporary, checkingPage: checking)
    }

    func testManualIdleUsesExistingFocusChecksWithoutMenuWakeups() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var schedule = MenuTickSchedule()
        let idle = chat()
        XCTAssertFalse(idle.canPoll)
        XCTAssertFalse(idle.wantsTranscript)
        schedule.checkedAccess(now: start)
        var checks = 0
        for second in 1...60 {
            let now = start.addingTimeInterval(Double(second))
            XCTAssertFalse(schedule.update(now: now, chat: idle, waitingOnPermission: false,
                                           guidingPermission: false, nextPoll: .distantPast))
            XCTAssertNil(schedule.fireDelay(now: now))
            if schedule.needsIdleCheck(now: now) {
                checks += 1
                schedule.checkedAccess(now: now)
            }
            XCTAssertFalse(schedule.needsIdleCheck(now: now))
        }
        XCTAssertEqual(checks, 30)
    }

    func testReplyAndPermissionTransitionsRearmAndCancelWithoutFocusChange() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        var schedule = MenuTickSchedule()
        let debounce = now.addingTimeInterval(0.12)
        func update(_ demand: MenuTickSchedule.ChatDemand?, permission: Bool = false) {
            XCTAssertTrue(schedule.update(now: now, chat: demand, waitingOnPermission: permission,
                                          guidingPermission: permission, nextPoll: debounce))
        }
        update(chat(inline: true))
        XCTAssertEqual(schedule.deadline, debounce)
        XCTAssertFalse(schedule.needsIdleCheck(now: now))
        update(chat())
        XCTAssertNil(schedule.deadline)
        update(chat(inline: true, busy: true, temporary: true))
        XCTAssertEqual(schedule.deadline, debounce)
        update(chat(inline: true, busy: true, temporary: true, checking: true))
        XCTAssertEqual(schedule.deadline, now.addingTimeInterval(1.5))
        update(chat())
        XCTAssertNil(schedule.deadline)
        update(nil, permission: true)
        XCTAssertEqual(schedule.deadline, now.addingTimeInterval(0.6))
        update(chat())
        XCTAssertNil(schedule.deadline)
    }

    func testRecoveryDoesNotQueueIneligiblePollsOrLoseGenerationHints() {
        for demand in [chat(active: false), chat(busy: true), chat(inline: true, details: true),
                       chat(inline: true, eligible: false)] {
            XCTAssertTrue(demand.needsHeartbeat)
            XCTAssertFalse(demand.canPoll)
            XCTAssertFalse(demand.wantsTranscript)
        }
        let generating = chat(inline: true, busy: true)
        XCTAssertTrue(generating.wantsTranscript)
        XCTAssertFalse(generating.canPoll)
        let ready = chat(inline: true)
        XCTAssertTrue(ready.wantsTranscript)
        XCTAssertTrue(ready.canPoll)
    }

    func testPausedPermissionChecksStopForHiddenOrMinimizedWindows() {
        for windows in [[], [hidden], [minimized], [hidden, minimized], [minimized, hidden], [minimized, minimized]] {
            XCTAssertFalse(needsPolling(windows))
        }
    }

    func testEitherVisibleWindowKeepsPausedPermissionChecksActive() {
        for windows in [[visible], [visible, minimized], [minimized, visible], [hidden, visible], [visible, hidden]] {
            XCTAssertTrue(needsPolling(windows))
        }
    }

    func testMinimizingCancelsAndRestoringRearmsThePermissionHeartbeat() {
        for interval in [0.6, 1.5] {
            var schedule = MenuTickSchedule()
            let start = Date(timeIntervalSinceReferenceDate: 1_000)
            func update(_ windows: [WindowState], at now: Date) -> Bool {
                schedule.update(now: now, heartbeatInterval: needsPolling(windows) ? interval : nil, nextPoll: nil)
            }

            XCTAssertTrue(update([visible, hidden], at: start))
            XCTAssertEqual(schedule.deadline, start.addingTimeInterval(interval))
            let minimizedAt = start.addingTimeInterval(0.1)
            XCTAssertTrue(update([minimized, hidden], at: minimizedAt))
            XCTAssertNil(schedule.deadline)
            XCTAssertNil(schedule.fireDelay(now: minimizedAt))
            XCTAssertFalse(update([minimized, hidden], at: minimizedAt))

            let restoredAt = start.addingTimeInterval(10)
            XCTAssertTrue(update([visible, hidden], at: restoredAt))
            XCTAssertEqual(schedule.deadline, restoredAt.addingTimeInterval(interval))
        }
    }

    func testEnabledPermissionRecoveryContinuesWithoutVisibleWindows() {
        for windows in [[], [hidden], [minimized], [minimized, minimized]] {
            XCTAssertTrue(needsPolling(windows, enabled: true))
        }
    }

    func testGrantedPermissionsDoNotLeaveAPermissionHeartbeat() {
        XCTAssertFalse(needsPolling([visible, visible], missing: false))
        XCTAssertFalse(needsPolling([visible, minimized], enabled: true, missing: false))
    }

    func testActiveChatSchedulingDoesNotQueryWindowState() {
        func inspect() -> [WindowState] {
            XCTFail("Window state is only needed when paused and missing permissions")
            return []
        }
        XCTAssertFalse(MenuTickSchedule.needsPermissionPolling(permissionsMissing: false, enabled: true, windows: inspect()))
        XCTAssertTrue(MenuTickSchedule.needsPermissionPolling(permissionsMissing: true, enabled: true, windows: inspect()))
    }
}
