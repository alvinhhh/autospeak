import AppKit

// Run on a fresh, disposable Mac. Inspect only the windows of the process we launch.
@main struct FirstLaunch {
  static let bundleID = "com.alvin.autospeak"

  @MainActor
  static func main() async {
    do { try await checkLaunch() }
    catch {
      FileHandle.standardError.write(Data("First launch failed: \(error.localizedDescription)\n".utf8))
      exit(1)
    }
  }

  @MainActor
  static func checkLaunch() async throws {
    let url = URL(fileURLWithPath: "/Applications/Autospeak.app", isDirectory: true)
    let workspace = NSWorkspace.shared
    guard ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
          NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty,
          UserDefaults.standard.persistentDomain(forName: bundleID)?["AutospeakConfig"] == nil else {
      throw Failure("A fresh hosted Mac is required")
    }
    let clock = ContinuousClock()
    let start = clock.now
    let app = try await workspace.openApplication(at: url, configuration: .init())
    guard app.bundleIdentifier == bundleID, app.bundleURL?.path == url.path else {
      throw Failure("Launch Services opened the wrong app")
    }
    defer { if !app.isTerminated { app.terminate() } }
    // Launch Services can return before the application's first event loop.
    // Measure actual startup separately from time spent waiting for the host.
    let deadline = clock.now + .seconds(90)
    var previous = ""
    while clock.now < deadline {
      guard !app.isTerminated else { throw Failure("Autospeak exited before showing Setup") }
      let windows = appWindows(pid: app.processIdentifier)
      let state = "launched=\(app.isFinishedLaunching) hidden=\(app.isHidden) windows=\(windows.map(\.description))"
      if state != previous {
        print("After \(start.duration(to: clock.now)): \(state)")
        previous = state
      }
      if windows.contains(where: \.isSetup) {
        try await Task.sleep(for: .seconds(1))
        guard !app.isTerminated, appWindows(pid: app.processIdentifier).contains(where: \.isSetup) else {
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
    throw Failure("Setup did not become visible. Last state: \(previous)")
  }

  struct Window {
    let width, height: Int
    let visible: Bool
    let title: String?

    var description: String {
      var label = "redacted"
      if let title, !title.isEmpty { label = title == "Set Up Autospeak" ? "setup" : "other" }
      return "\(width)x\(height) visible=\(visible) title=\(label)"
    }
    var isSetup: Bool {
      guard visible else { return false }
      // Window titles may be redacted without Screen Recording access.
      if let title, !title.isEmpty { return title == "Set Up Autospeak" }
      return (462...580).contains(width) && (460...630).contains(height)
    }
  }

  static func appWindows(pid: pid_t) -> [Window] {
    let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.compactMap { window in
      guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
            window[kCGWindowLayer as String] as? Int == 0,
            let bounds = window[kCGWindowBounds as String] as? [String: Double],
            let width = bounds["Width"], let height = bounds["Height"] else { return nil }
      return Window(width: Int(width), height: Int(height),
                    visible: window[kCGWindowIsOnscreen as String] as? Bool == true,
                    title: window[kCGWindowName as String] as? String)
    }
  }

  struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
  }
}
