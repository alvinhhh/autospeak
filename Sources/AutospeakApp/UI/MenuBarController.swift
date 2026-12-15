import AutospeakCore
import Combine
import SwiftUI

private enum ConfigStore {
  static let key = "AutospeakConfig"

  static func load() -> (config: AutospeakConfig, corruptedSavedData: Bool) {
    guard let data = UserDefaults.standard.data(forKey: key) else {
      return (AutospeakConfig(), false)
    }
    if let decoded = try? JSONDecoder().decode(AutospeakConfig.self, from: data) {
      return (decoded, false)
    }
    return (AutospeakConfig(isEnabled: false, attachScreenshotForDetails: false), true)
  }

  static func save(_ config: AutospeakConfig) {
    if let data = try? JSONEncoder().encode(config) {
      UserDefaults.standard.set(data, forKey: key)
    }
  }
}

@MainActor final class MenuBarController: NSObject, NSMenuDelegate {
  let capture = ScreenCaptureService()
  let ghost = GhostTextOverlayPanel()
  let c: AutospeakCoordinator
  let tracker: AccessibilityTracker
  private let codexBackend: CodexBackend?
  private let corruptedConfigOnLaunch: Bool

  lazy var details = DetailsPopoverPanel(c)
  lazy var keyboard = KeyboardInterceptor { [weak self] delivery in
    guard let self else { return }
    switch delivery.event {
    case .mouseClick, .scrollOrWindowMoved, .otherPrintableOrEditingKey, .escape, .returnOrEnter:
      break
    default:
      guard self.tracker.readLiveSnapshot()?.matchesComposer(self.c.activeSnapshot) == true else { return }
    }
    Task {
      await self.c.handleKeyEvent(
        delivery.event,
        expectedToken: delivery.expectedToken,
        isGhostTruncated: delivery.isGhostTruncated
      )
    }
  }

  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private var subscriptions = Set<AnyCancellable>()
  private var settings: NSWindow?
  private var timer: Timer?
  private var latest: FocusedComposerSnapshot?
  private var lastRenderResult: GhostRenderResult = .hidden
  private var renderScheduled = false
  private var quickPollTask: Task<Void, Never>?

  init(mock: Bool, requestPermissionsOnLaunch: Bool = false) {
    CodexBackend.reapStaleTempDirectories()
    let loaded = ConfigStore.load()
    corruptedConfigOnLaunch = loaded.corruptedSavedData

    var activeConfigBox = loaded.config
    let trackerInstance = AccessibilityTracker(configProvider: { activeConfigBox })
    self.tracker = trackerInstance

    let backendInstance: any SuggestionBackend
    if mock {
      self.codexBackend = nil
      backendInstance = MockSuggestionBackend()
    } else {
      let real = CodexBackend(config: loaded.config)
      self.codexBackend = real
      backendInstance = real
    }

    let inserter = TextInsertionService(tracker: trackerInstance)
    c = AutospeakCoordinator(
      config: loaded.config,
      backend: backendInstance,
      capturer: capture,
      inserter: inserter
    )
    super.init()

    c.focusRevalidator = { [weak trackerInstance] in
      trackerInstance?.readLiveSnapshot()
    }

    item.button?.image = NSImage(
      systemSymbolName: "text.bubble", accessibilityDescription: "Autospeak")
    item.menu = NSMenu()
    item.menu?.delegate = self

    // Single authoritative owner for config synchronization & persistence.
    c.$config.dropFirst().sink { [weak self] value in
      activeConfigBox = value
      self?.codexBackend?.updateConfig(value)
      ConfigStore.save(value)
    }.store(in: &subscriptions)

    // Coalesce burst objectWillChange publications into a single bitmap render on the main loop.
    c.objectWillChange.sink { [weak self] in
      guard let self, !self.renderScheduled else { return }
      self.renderScheduled = true
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.renderScheduled = false
        self.render()
      }
    }.store(in: &subscriptions)

    tracker.onSnapshotChange = { [weak self] snapshot in
      guard let self else { return }
      self.latest = snapshot
      self.lastRenderResult = .hidden
      self.quickPollTask?.cancel()
      self.quickPollTask = nil
      self.keyboard.update(self.c, enabled: false, ghostRendered: false, isGhostTruncated: false)
      self.ghost.hide()
      self.quickPollTask = Task { [weak self] in
        guard let self else { return }
        await self.c.handleFocusUpdate(snapshot)
        guard !Task.isCancelled, snapshot?.isEmpty == true,
              AXIsProcessTrusted(), self.capture.hasScreenRecordingPermission(), self.c.config.isEnabled
        else { return }
        // Fast initial capture (200ms settle) + targeted debounce follow-up instead of waiting for 1.5s ticks.
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled, self.latest == snapshot else { return }
        await self.c.pollCaptureIfNeeded()
        if !Task.isCancelled, self.c.awaitingDebounce, self.latest == snapshot {
          let waitMs = max(150, Int((self.c.config.debounceSeconds + 0.08) * 1000))
          try? await Task.sleep(for: .milliseconds(waitMs))
          guard !Task.isCancelled, self.latest == snapshot else { return }
          await self.c.pollCaptureIfNeeded()
        }
      }
    }
    tracker.onWindowMovedOrScrolled = { [weak self] in
      guard let self else { return }
      self.lastRenderResult = .hidden
      self.keyboard.update(self.c, enabled: false, ghostRendered: false, isGhostTruncated: false)
      self.ghost.hide()
    }

    for notification in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.publisher(for: notification, object: details.panel).sink {
        [weak self] _ in
        guard let self else { return }
        self.syncKeyboard()
      }.store(in: &subscriptions)
    }

    RuntimeDiagnostics.record("Startup", "Menu controller started")
    tick()
    if requestPermissionsOnLaunch {
      if !AXIsProcessTrusted() {
        tracker.requestAccessibilityPermissionIfNeeded()
      }
      if !capture.hasScreenRecordingPermission() {
        capture.requestScreenRecordingPermission()
      }
    }
    if !AXIsProcessTrusted() || !capture.hasScreenRecordingPermission() {
      openSettings()
    }
    timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
  }

  // Keep the exact pixels and tap tokens paired while OCR rechecks the visible reply.
  // Focus loss, edits, movement and permission changes still revoke the panel immediately.
  private var verifyingVisibleGhost: Bool {
    guard case .rendered = lastRenderResult else { return false }
    return c.isCapturing && !c.isGenerating && c.isGhostVisible && c.config.isEnabled &&
      latest != nil && latest == c.activeSnapshot && !details.panel.isKeyWindow
  }

  private func syncKeyboard() {
    if verifyingVisibleGhost { return }
    let enabled = c.config.isEnabled && latest == c.activeSnapshot && !details.panel.isKeyWindow
    switch lastRenderResult {
    case .rendered(let truncated):
      keyboard.update(c, enabled: enabled, ghostRendered: true, isGhostTruncated: truncated)
    case .hidden:
      keyboard.update(c, enabled: enabled, ghostRendered: false, isGhostTruncated: false)
    }
  }

  private var tracking = false
  private var permissionState: [Bool] = []

  private func tick() {
    let ax = AXIsProcessTrusted()
    let sc = capture.hasScreenRecordingPermission()
    let shouldTrack = ax && sc && c.config.isEnabled
    if shouldTrack != tracking {
      tracking = shouldTrack
      if shouldTrack {
        tracker.start()
      } else {
        tracker.stop()
        latest = nil
        ghost.hide()
      }
    }
    if permissionState != [ax, sc] {
      permissionState = [ax, sc]
      RuntimeDiagnostics.record("DeviceControl", ax ? "Device Control granted" : "Enable Device Control (Accessibility) in System Settings.", issue: !ax)
      RuntimeDiagnostics.record("ScreenRecording", sc ? "Screen Recording granted" : "Enable Screen & System Audio Recording in System Settings.", issue: !sc)
    }
    c.setPermissionsRequired(accessibility: ax, screenRecording: sc)
    guard ax, sc, c.config.isEnabled else {
      keyboard.stop()
      return
    }
    keyboard.start()
    Task {
      if latest != c.activeSnapshot { await c.handleFocusUpdate(latest) }
      await c.pollCaptureIfNeeded()
    }
  }

  private func render() {
    if !verifyingVisibleGhost {
      if c.isGhostVisible && !c.isBusy {
        lastRenderResult = ghost.show(c, displays: tracker.currentDisplayDescriptors())
      } else {
        lastRenderResult = .hidden
        ghost.hide()
      }
    }
    syncKeyboard()
    if c.isDetailsOpen, let s = c.activeSnapshot {
      details.show(at: s.windowFrameAX)
    } else {
      details.panel.orderOut(nil)
    }
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    let status: String
    if corruptedConfigOnLaunch && !c.config.isEnabled {
      status = "Paused (Saved settings reset — review Settings)"
    } else {
      switch c.status {
      case .paused: status = "Paused"
      case .idle: status = "Active"
      case .permissionsRequired: status = "Missing Permissions"
      case .watching(let app): status = "Watching " + app.displayName
      case .showingGhost:
        if case .rendered = lastRenderResult { status = "Ready" } else { status = "Waiting for inline text" }
      case .generating: status = "Generating"
      case .error(let message): status = message
      }
    }
    menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
    if let issue = RuntimeDiagnostics.shared.lastIssue {
      menu.addItem(withTitle: "Last diagnostic · " + issue, action: nil, keyEquivalent: "")
    }
    for (title, action) in [
      (c.config.isEnabled ? "Pause" : "Enable", #selector(toggle)),
      ("More Details (⌥D)", #selector(showDetails)),
      ("Refresh Suggestion (⌥R)", #selector(refresh)),
      ("Clear Memory", #selector(clear)),
      ("Run Visual Simulation Demo", #selector(demo)),
      ("Settings…", #selector(openSettings)),
      ("Quit Autospeak", #selector(quit)),
    ] {
      menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
    }
  }

  @objc func toggle() {
    c.config.isEnabled.toggle()
    if !c.config.isEnabled {
      latest = nil
      lastRenderResult = .hidden
      ghost.hide()
      keyboard.update(c, enabled: false, ghostRendered: false, isGhostTruncated: false)
    }
    tick()
  }

  @objc func showDetails() { Task { await c.handleKeyEvent(.keyD(modifiers: .option)) } }
  @objc func refresh() { Task { await c.handleKeyEvent(.keyR(modifiers: .option)) } }

  @objc func clear() {
    quickPollTask?.cancel()
    quickPollTask = nil
    latest = nil
    lastRenderResult = .hidden
    tracker.clearCachedFocus()
    ghost.hide()
    keyboard.update(c, enabled: false, ghostRendered: false, isGhostTruncated: false)
    c.clearMemory()
  }

  @objc func demo() {
    Task {
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "Autospeak-Demo-" + UUID().uuidString)
      do {
        try await VisualSimulationHarness.run(dir)
        NSWorkspace.shared.open(dir)
      } catch { NSAlert(error: error).runModal() }
    }
  }

  @objc func openSettings() {
    if settings == nil {
      let window = NSWindow(
        contentViewController: NSHostingController(
          rootView: SettingsView(c: c, tracker: tracker, capture: capture)))
      window.title = "Autospeak Settings"
      window.isReleasedWhenClosed = false
      window.center()
      settings = window
    }
    NSApp.activate(ignoringOtherApps: true)
    settings?.makeKeyAndOrderFront(nil)
  }

  @objc func quit() {
    clear()
    keyboard.stop()
    tracker.stop()
    NSApp.terminate(nil)
  }
}
