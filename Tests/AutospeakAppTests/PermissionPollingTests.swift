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
