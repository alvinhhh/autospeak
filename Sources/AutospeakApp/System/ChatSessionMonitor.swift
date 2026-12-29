import AppKit

/// Keep the different reasons for suspending chat access independent. The
/// display can wake before the user unlocks the screen or returns to this session.
@MainActor final class ChatSessionMonitor: NSObject {
  private static let workspaceEvents: [Notification.Name: Notification.Name] = [
    NSWorkspace.willSleepNotification: NSWorkspace.didWakeNotification,
    NSWorkspace.screensDidSleepNotification: NSWorkspace.screensDidWakeNotification,
    NSWorkspace.sessionDidResignActiveNotification: NSWorkspace.sessionDidBecomeActiveNotification
  ]
  private static let locked = Notification.Name("com.apple.screenIsLocked")
  private static let unlocked = Notification.Name("com.apple.screenIsUnlocked")
  private let workspace: NotificationCenter
  private let screen: NotificationCenter
  private var waiting: Set<Notification.Name> = []
  var onChange: ((Bool) -> Void)?
  var isSuspended: Bool { !waiting.isEmpty }
  var waitingForUnlockOnly: Bool { waiting.count == 1 && waiting.contains(Self.unlocked) }

  init(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
       screen: NotificationCenter = DistributedNotificationCenter.default()) {
    self.workspace = workspace
    self.screen = screen
    super.init()
    for (pause, resume) in Self.workspaceEvents {
      for event in [pause, resume] {
        workspace.addObserver(self, selector: #selector(workspaceChanged(_:)), name: event, object: nil)
      }
    }

    // Distributed notifications are best-effort hints. Ignore their payloads
    // and never use them to clear a workspace suspension or grant access.
    for event in [Self.locked, Self.unlocked] {
      if let distributed = screen as? DistributedNotificationCenter {
        distributed.addObserver(self, selector: #selector(lockChanged(_:)), name: event, object: nil,
                                suspensionBehavior: .deliverImmediately)
      } else {
        screen.addObserver(self, selector: #selector(lockChanged(_:)), name: event, object: nil)
      }
    }
  }

  deinit {
    workspace.removeObserver(self)
    screen.removeObserver(self)
  }

  @objc private func workspaceChanged(_ event: Notification) {
    if let resume = Self.workspaceEvents[event.name] { suspend(until: resume) }
    else { resume(event.name) }
  }

  @objc private func lockChanged(_ event: Notification) {
    switch event.name {
    case Self.locked: suspend(until: Self.unlocked)
    case Self.unlocked: resume(Self.unlocked)
    default: break
    }
  }

  // A lost unlock notification must not require quitting the app. The menu
  // action goes through the same permission and focus checks as a normal wake.
  func resumeAfterLock() {
    guard waitingForUnlockOnly else { return }
    resume(Self.unlocked)
  }

  private func suspend(until event: Notification.Name) {
    if waiting.insert(event).inserted && waiting.count == 1 { onChange?(true) }
  }

  private func resume(_ event: Notification.Name) {
    if waiting.remove(event) != nil && waiting.isEmpty { onChange?(false) }
  }
}
