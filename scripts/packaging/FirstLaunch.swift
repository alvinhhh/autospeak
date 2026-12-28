import AppKit

// Run on a fresh, disposable Mac. Inspect only the windows of the process we launch.
@main struct FirstLaunch {
  static let bundleID = "com.alvin.autospeak"

  @MainActor
  static func main() async throws {
    let url = URL(fileURLWithPath: "/Applications/Autospeak.app", isDirectory: true)
    let workspace = NSWorkspace.shared
    guard ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
          NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty,
          UserDefaults.standard.persistentDomain(forName: bundleID)?["AutospeakConfig"] == nil else {
      throw Failure("A fresh hosted Mac is required")
    }
    let app = try await workspace.openApplication(at: url, configuration: .init())
    guard app.bundleIdentifier == bundleID, app.bundleURL?.path == url.path else {
      throw Failure("Launch Services opened the wrong app")
    }
    defer { if !app.isTerminated { app.terminate() } }
    let deadline = Date().addingTimeInterval(30)
    while !app.isTerminated && Date() < deadline {
      if hasSetupWindow(pid: app.processIdentifier) {
        try await Task.sleep(for: .seconds(1))
        guard !app.isTerminated, hasSetupWindow(pid: app.processIdentifier) else {
          throw Failure("Setup closed unexpectedly")
        }
        let saved = UserDefaults.standard.persistentDomain(forName: bundleID)
        guard saved?["AutospeakConfig"] == nil, saved?["AutospeakSetupStarted"] == nil else {
          throw Failure("Setup changed the profile without input")
        }
        print("Launch Services opened the installed app and displayed the first-run window.")
        return
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    throw Failure("No first-run window appeared")
  }

  static func hasSetupWindow(pid: pid_t) -> Bool {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.contains { window in
      guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
            window[kCGWindowLayer as String] as? Int == 0,
            let bounds = window[kCGWindowBounds as String] as? [String: Double],
            let width = bounds["Width"], let height = bounds["Height"] else { return false }
      // macOS may redact other apps' window titles without Screen Recording access.
      if let title = window[kCGWindowName as String] as? String, !title.isEmpty {
        return title == "Set Up Autospeak"
      }
      return (462...580).contains(width) && (460...630).contains(height)
    }
  }

  struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
  }
}
