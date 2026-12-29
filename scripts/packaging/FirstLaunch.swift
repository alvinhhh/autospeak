import AppKit
import AutospeakCore

// Run on a fresh, disposable Mac. Inspect only the windows of the process we launch.
@main struct FirstLaunch {
  static let bundleID = "com.alvin.autospeak"
  enum Phase: String { case installer, installed, seed, previous, update, replaced }
  enum Screen: String {
    case installer = "Install Autospeak"
    case setup = "Set Up Autospeak"
    case repair = "Restore Autospeak Access"
  }

  // Use the bytes written by the previous release, even if the current
  // encoder or its defaults change. The workflow runs from the project root.
  static func previousSettings() throws -> (bytes: Data, config: AutospeakConfig) {
    let data = try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/Settings-0.7.1.json"))
    let settings = try JSONDecoder().decode(AutospeakConfig.self, from: data)
    guard !settings.isEnabled, settings.enabledApps == [.messages], settings.usesLocalModel,
          settings.temporaryLocalReplies, settings.refreshesOnDevice,
          settings.provider == .claude, settings.providerModel == "sonnet",
          !settings.conversation.automaticSuggestions, !settings.conversation.prepareRecentReplies,
          settings.conversation.continueWhileTyping, settings.conversation.historyMinutes == 37 else {
      throw Failure("Could not restore the 0.7.1 profile")
    }
    return (data, settings)
  }

  static func verifyProfile(_ phase: Phase) throws {
    let saved = UserDefaults.standard.persistentDomain(forName: bundleID)
    guard saved?["AutospeakSetupStarted"] == nil, saved?["AutospeakSetupRequested"] == nil else {
      throw Failure("Setup advanced without input")
    }
    if phase == .previous || phase == .update || phase == .replaced {
      let original = try previousSettings().config
      guard let data = saved?["AutospeakConfig"] as? Data,
            try JSONDecoder().decode(AutospeakConfig.self, from: data) == original else {
        throw Failure("The saved settings changed during \(phase.rawValue)")
      }
    } else if saved?["AutospeakConfig"] != nil {
      throw Failure("Expected a fresh profile")
    }
  }

  @MainActor
  static func main() async {
    do { try await checkLaunch() }
    catch {
      FileHandle.standardError.write(Data("Installation check failed: \(error.localizedDescription)\n".utf8))
      exit(1)
    }
  }

  @MainActor
  static func checkLaunch() async throws {
    let env = ProcessInfo.processInfo.environment
    guard env["RUNNER_ENVIRONMENT"] == "github-hosted", env["GITHUB_ACTIONS"] == "true",
          let temporary = env["RUNNER_TEMP"], CommandLine.arguments.count == 2,
          let phase = Phase(rawValue: CommandLine.arguments[1]),
          NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
      throw Failure("A fresh hosted Mac and an installation phase are required")
    }
    try verifyProfile(phase)
    if phase == .seed {
      guard let defaults = UserDefaults(suiteName: bundleID) else { throw Failure("Cannot open test preferences") }
      defaults.set(try previousSettings().bytes, forKey: "AutospeakConfig")
      guard defaults.synchronize() else { throw Failure("Cannot save test preferences") }
      try verifyProfile(.previous)
      print("Saved the paused 0.7.1 profile.")
      return
    }

    let installer = phase == .installer || phase == .update
    let screen: Screen = installer ? .installer : (phase == .replaced ? .repair : .setup)
    let title = screen.rawValue
    let folder = installer ? temporary + "/installer" : "/Applications"
    let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("Autospeak.app")
    let workspace = NSWorkspace.shared
    let clock = ContinuousClock()
    let start = clock.now
    let app = try await workspace.openApplication(at: url, configuration: .init())
    guard app.bundleIdentifier == bundleID, app.bundleURL?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path else {
      throw Failure("Launch Services opened the wrong app")
    }
    defer { if !app.isTerminated { app.terminate() } }
    // Launch Services can return before the application's first event loop.
    // Measure actual startup separately from time spent waiting for the host.
    let deadline = clock.now + .seconds(90)
    var previous = ""
    while clock.now < deadline {
      guard !app.isTerminated else {
        throw Failure("Autospeak exited after \(start.duration(to: clock.now)) before showing \(title)")
      }
      let windows = appWindows(pid: app.processIdentifier)
      let state = "launched=\(app.isFinishedLaunching) hidden=\(app.isHidden) windows=\(windows.map(\.description))"
      if state != previous {
        print("After \(start.duration(to: clock.now)): \(state)")
        previous = state
      }
      if screen == .repair && windows.contains(where: { $0.visible && $0.title == Screen.setup.rawValue }) {
        throw Failure("The upgraded app opened first-run setup for a saved profile")
      }
      if windows.contains(where: { $0.matches(screen) }) {
        try await Task.sleep(for: .seconds(1))
        guard !app.isTerminated, app.activationPolicy == (installer ? .regular : .accessory),
              appWindows(pid: app.processIdentifier).contains(where: { $0.matches(screen) }) else {
          throw Failure("Expected a stable window with the correct activation policy")
        }
        try verifyProfile(phase)
        guard app.terminate() else { throw Failure("Could not quit the tested copy") }
        let quitDeadline = clock.now + .seconds(15)
        while !app.isTerminated && clock.now < quitDeadline { try await Task.sleep(for: .milliseconds(100)) }
        guard app.isTerminated else { throw Failure("The tested copy did not quit") }
        try verifyProfile(phase)
        print("Launch Services displayed \(title) and preserved the \(phase.rawValue) profile.")
        return
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    throw Failure("\(title) did not become visible. Last state: \(previous)")
  }

  struct Window {
    let width, height: Int
    let visible: Bool
    let title: String?

    var description: String {
      var label = "redacted"
      if let title, !title.isEmpty { label = Screen(rawValue: title)?.rawValue ?? "other" }
      return "\(width)x\(height) visible=\(visible) title=\(label)"
    }
    func matches(_ expected: Screen) -> Bool {
      guard visible else { return false }
      if let title, !title.isEmpty { return title == expected.rawValue }
      // First-run setup and permission repair have identical dimensions.
      // A redacted window cannot establish that the saved profile was recognized.
      guard expected != .repair else { return false }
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
