import AppKit
import XCTest
@testable import AutospeakApp

final class ChatSessionMonitorTests: XCTestCase {
  private let locked = Notification.Name("com.apple.screenIsLocked")
  private let unlocked = Notification.Name("com.apple.screenIsUnlocked")

  @MainActor func testDuplicateLockAndUnlockOnlyChangeTrackingOnce() {
    let workspace = NotificationCenter(), screen = NotificationCenter()
    let monitor = ChatSessionMonitor(workspace: workspace, screen: screen)
    var states: [Bool] = []
    monitor.onChange = {
      XCTAssertEqual($0, monitor.isSuspended)
      states.append($0)
    }
    defer { monitor.onChange = nil }
    screen.post(name: unlocked, object: nil)
    XCTAssertFalse(monitor.isSuspended)
    for _ in 0..<3 { screen.post(name: locked, object: nil) }
    XCTAssertTrue(monitor.waitingForUnlockOnly)
    XCTAssertEqual(states, [true])
    for _ in 0..<3 { screen.post(name: unlocked, object: nil) }
    XCTAssertFalse(monitor.isSuspended)
    XCTAssertEqual(states, [true, false])
  }

  @MainActor func testWakeAndUnlockEachWaitForAllOtherReasonsToClear() {
    let workspace = NotificationCenter(), screen = NotificationCenter()
    let pairs = [
      (screen, locked, unlocked),
      (workspace, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
      (workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
      (workspace, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
    ]
    let monitor = ChatSessionMonitor(workspace: workspace, screen: screen)
    var states: [Bool] = []
    monitor.onChange = { states.append($0) }
    for (index, last) in pairs.enumerated() {
      states.removeAll()
      for (center, pause, _) in pairs.reversed() { center.post(name: pause, object: nil) }
      for (i, pair) in pairs.enumerated() where i != index {
        pair.0.post(name: pair.2, object: nil)
        XCTAssertTrue(monitor.isSuspended)
        XCTAssertEqual(states, [true])
      }
      XCTAssertEqual(monitor.waitingForUnlockOnly, index == 0)
      last.0.post(name: last.2, object: nil)
      XCTAssertEqual(states, [true, false])
      XCTAssertFalse(monitor.isSuspended)
    }
  }

  @MainActor func testLockNotificationsCannotResumeAnInactiveWorkspace() {
    let workspace = NotificationCenter(), screen = NotificationCenter()
    let monitor = ChatSessionMonitor(workspace: workspace, screen: screen)
    var states: [Bool] = []
    monitor.onChange = { states.append($0) }
    workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    screen.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    screen.post(name: unlocked, object: nil, userInfo: ["status": "active"])
    monitor.resumeAfterLock()
    XCTAssertTrue(monitor.isSuspended)
    XCTAssertEqual(states, [true])
    workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    XCTAssertEqual(states, [true, false])
  }

  @MainActor func testManualRecoveryOnlyWorksForAnIsolatedMissedUnlock() {
    let workspace = NotificationCenter(), screen = NotificationCenter()
    let monitor = ChatSessionMonitor(workspace: workspace, screen: screen)
    var states: [Bool] = []
    monitor.onChange = { states.append($0) }
    screen.post(name: locked, object: nil)
    workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    monitor.resumeAfterLock()
    workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    workspace.post(name: unlocked, object: nil)
    XCTAssertEqual(states, [true])
    XCTAssertTrue(monitor.waitingForUnlockOnly)
    monitor.resumeAfterLock()
    screen.post(name: unlocked, object: nil)
    XCTAssertEqual(states, [true, false])
  }
}
