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

/// Coalesce short-lived completions during a burst of verified draft changes.
/// The first edit, deliberate typing and returning to an empty editor are immediate.
struct DraftPresentationTiming {
  private static let interval: Duration = .milliseconds(100)
  private var previous: (focus: UUID, time: ContinuousClock.Instant)?
  private(set) var deadline: ContinuousClock.Instant?

  mutating func observe(_ snapshot: FocusedComposerSnapshot?, now: ContinuousClock.Instant = .now) {
    deadline = nil
    guard let snapshot, snapshot.canSuggestInline, !snapshot.isEmpty, snapshot.draft != nil else {
      previous = nil
      return
    }
    if let previous, previous.focus == snapshot.focusToken, now - previous.time < Self.interval {
      deadline = now + Self.interval
    }
    previous = (snapshot.focusToken, now)
  }
}

@MainActor final class MenuBarController: NSObject, NSMenuDelegate, NSWindowDelegate, NSApplicationDelegate {
  let capture: ScreenCaptureService
  private var overlay: GhostTextOverlayPanel?
  private var detailPanel: DetailsPopoverPanel?
  let c: AutospeakCoordinator
  let tracker: AccessibilityTracker
  private let cliBackend: CLIBackend?
  private let localBackend: LocalSuggestionBackend?
  private let corruptedConfigOnLaunch: Bool
  private var memoryPressure: DispatchSourceMemoryPressure?
  private var suspendedUntil: Set<Notification.Name> = []
  private static let suspensionEvents: [Notification.Name: Notification.Name] = [
    NSWorkspace.willSleepNotification: NSWorkspace.didWakeNotification,
    NSWorkspace.screensDidSleepNotification: NSWorkspace.screensDidWakeNotification,
    NSWorkspace.sessionDidResignActiveNotification: NSWorkspace.sessionDidBecomeActiveNotification
  ]

  private func details() -> DetailsPopoverPanel {
    if let detailPanel { return detailPanel }
    let panel = DetailsPopoverPanel(c)
    detailPanel = panel
    for notification in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.publisher(for: notification, object: panel.panel).sink { [weak self] _ in
        self?.renderInline()
      }.store(in: &subscriptions)
    }
    return panel
  }
  lazy var keyboard = KeyboardInterceptor { [weak self] delivery in
    guard let self else { return }
    switch delivery.event {
    case .mouseClick, .scrollOrWindowMoved:
      self.tracker.recheckAfterPointer()
      return
    case .otherPrintableOrEditingKey, .escape, .returnOrEnter:
      break
    default:
      // The coordinator checks the live target again before accepting a token.
      if delivery.acceptedKey == nil {
        guard self.tracker.readLiveSnapshot()?.matchesComposer(self.c.activeSnapshot) == true else { return }
      }
    }
    let edit = delivery.acceptedKey.map {
      TextInsertionService(tracker: self.tracker, acceptedKey: $0, editor: self.c.activeApp)
    }
    await self.c.handleKeyEvent(
      delivery.event,
      expectedToken: delivery.expectedToken,
      isGhostTruncated: delivery.isGhostTruncated,
      sendOrigin: delivery.sendOrigin,
      via: edit
    )
  }

  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private var subscriptions = Set<AnyCancellable>()
  private var settings: NSWindow?
  private var session: SettingsSession?
  private var timer: Timer?
  private var draftTiming = DraftPresentationTiming()
  private var deferredRender: Task<Void, Never>?
  private var latest: FocusedComposerSnapshot? {
    didSet {
      deferredRender?.cancel()
      deferredRender = nil
      if latest == nil || oldValue?.focusToken != latest?.focusToken || oldValue?.draft != latest?.draft {
        draftTiming.observe(latest)
      }
    }
  }
  private var lastRenderResult: GhostRenderResult = .hidden
  private var renderScheduled = false
  private var quickPollTask: Task<Void, Never>?
  private var nextPoll = Date.distantPast
  private var pollNumber: UInt64 = 0
  private var lastRender: (text: String, snapshot: FocusedComposerSnapshot, image: CGImage?, tabHint: Bool)?

  init(mock: MockSuggestionBackend? = nil, requestPermissionsOnLaunch: Bool = false) {
    Task.detached(priority: .utility) { CodexBackend.reapStaleTempDirectories() }
    var loaded = ConfigStore.load()
    let firstRun = mock == nil && UserDefaults.standard.object(forKey: ConfigStore.key) == nil
    if firstRun { loaded.config.isEnabled = false }
    corruptedConfigOnLaunch = loaded.corruptedSavedData

    var activeConfigBox = loaded.config
    let trackerInstance = AccessibilityTracker(configProvider: { activeConfigBox })
    self.tracker = trackerInstance
    self.capture = ScreenCaptureService(tracker: trackerInstance)

    let backendInstance: any SuggestionBackend
    if let mock {
      self.cliBackend = nil
      self.localBackend = nil
      backendInstance = mock
    } else {
      let real = CLIBackend(config: loaded.config)
      self.cliBackend = real
      self.localBackend = LocalSuggestionBackend(config: loaded.config)
      backendInstance = real
    }

    let inserter = TextInsertionService(tracker: trackerInstance)
    c = AutospeakCoordinator(
      config: loaded.config,
      backend: backendInstance,
      localBackend: localBackend ?? mock,
      capturer: capture,
      inserter: inserter
    )
    super.init()
    for event in Array(Self.suspensionEvents.keys) + Array(Self.suspensionEvents.values) {
      NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sessionChanged(_:)), name: event, object: nil)
    }
    let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    pressure.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.c.releaseUnusedMemory()
        if !self.c.isGenerating { self.localBackend?.unload() }
      }
    }
    self.memoryPressure = pressure
    pressure.activate()

    c.focusRevalidator = { [weak trackerInstance] in
      trackerInstance?.readLiveSnapshot()
    }
    capture.onFirstComposerCapture = { [weak self] snapshot in
      guard let self, self.c.isCapturing, self.c.config.isEnabled, !self.c.isDetailsOpen,
            self.c.activeSnapshot == snapshot, self.latest == snapshot else { return }
      if self.overlay == nil { self.overlay = GhostTextOverlayPanel() }
      self.capture.onFirstComposerCapture = nil
    }

    item.button?.image = NSImage(
      systemSymbolName: "text.bubble", accessibilityDescription: "Autospeak")
    item.button?.toolTip = "Autospeak"
    item.menu = NSMenu()
    item.menu?.autoenablesItems = false
    item.menu?.delegate = self

    // Single authoritative owner for config synchronization & persistence.
    c.$config.dropFirst().sink { [weak self] value in
      activeConfigBox = value
      self?.cliBackend?.updateConfig(value)
      self?.localBackend?.updateConfig(value)
      self?.nextPoll = .distantPast
      ConfigStore.save(value)
      // Published properties call their subscribers before the new value is installed.
      DispatchQueue.main.async { [weak self] in
        guard let self, self.c.config == value else { return }
        self.applyPreferences()
      }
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

    tracker.onAppDeparture = { [weak self] in self?.dropFocus(appSwitch: true) }
    tracker.onPrivacyBoundary = { [weak self] in self?.c.discardPreparedReplies() }
    tracker.onDiscardInterruptedReply = { [weak self] in self?.c.discardInterruptedReply() }
    tracker.onSnapshotChange = { [weak self] snapshot in
      guard let self else { return }
      guard let snapshot else { self.dropFocus(appSwitch: false); return }
      let firstVisit = self.latest?.focusToken != snapshot.focusToken
      let keepPreview = self.c.canKeepPreview(whenFocusing: snapshot) &&
        self.lastRender?.snapshot == self.c.activeSnapshot && self.lastRender?.text == self.c.activeGhostText
      self.latest = snapshot
      self.quickPollTask?.cancel()
      self.quickPollTask = nil
      // Leave a recovery check even if a Tab insertion is still finishing.
      self.pollNumber &+= 1
      self.nextPoll = Date().addingTimeInterval(self.c.config.conversation.checkInterval)
      self.keyboard.update(self.c, enabled: false, ghostRendered: false, isGhostTruncated: false)
      if !keepPreview {
        self.lastRenderResult = .hidden
        self.lastRender = nil
        self.overlay?.hide()
      }
      self.quickPollTask = Task { [weak self] in
        guard let self, !Task.isCancelled, self.latest == snapshot else { return }
        self.quickPollTask = nil
        defer { self.scheduleTick() }
        guard AXIsProcessTrusted(), self.capture.hasScreenRecordingPermission(), self.c.config.isEnabled else {
          self.tick()
          return
        }
        if snapshot.hasKeyboardFocus { self.keyboard.start() } else { self.keyboard.stop() }
        await self.c.handleFocusUpdate(snapshot)
        guard !keepPreview, !Task.isCancelled, snapshot.canSuggestInline, self.latest == snapshot else { return }
        let prewarm = firstVisit && self.c.shouldPrewarmLocalModel
        if prewarm { self.localBackend?.prewarm() }
        // AX notifications are coalesced. The coordinator applies the selected typing pause.
        await self.poll()
        if firstVisit, !prewarm, self.latest == snapshot, self.c.awaitingDebounce,
           self.c.shouldPrewarmLocalModel { self.localBackend?.prewarm() }
      }
    }
    tracker.onTranscriptChange = { [weak self] in
      guard let self, let snapshot = self.latest, snapshot.canSuggestInline, !self.c.isDetailsOpen,
            self.c.config.conversation.automaticSuggestions || self.c.isGhostVisible else { return }
      Task { [weak self] in
        guard let self, self.latest == snapshot else { return }
        if self.c.isGenerating { await self.c.checkIncomingWhileGenerating() }
        if self.latest == snapshot { await self.poll(incomingHint: true) }
      }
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
    if firstRun || corruptedConfigOnLaunch || !AXIsProcessTrusted() || !capture.hasScreenRecordingPermission() {
      openSetup()
    }
  }

  private func dropFocus(appSwitch: Bool) {
    let recover = !appSwitch && tracker.recoveringEditor && overlay?.isPresented == true
    latest = nil
    quickPollTask?.cancel()
    quickPollTask = nil
    pollNumber &+= 1
    nextPoll = .distantPast
    keyboard.update(c, enabled: false, ghostRendered: false, isGhostTruncated: false)
    keyboard.stop()
    lastRenderResult = .hidden
    lastRender = nil
    overlay?.hide()
    if appSwitch { c.leaveForAnotherApp() }
    else if recover { c.interruptVisibleEditor() }
    else { c.clearMemory() }
    scheduleTick()
  }

  @objc private func sessionChanged(_ event: Notification) {
    if let wake = Self.suspensionEvents[event.name] {
      suspendedUntil.insert(wake)
      guard suspendedUntil.count == 1 else { return }
      timer?.invalidate()
      timer = nil
      tracking = false
      tracker.stop()
      dropFocus(appSwitch: false)
      localBackend?.unload()
    } else if suspendedUntil.remove(event.name) != nil, suspendedUntil.isEmpty {
      tick()
    }
  }

  // Keep the exact pixels and tap tokens paired while OCR rechecks the visible reply.
  // Focus loss, edits, movement and permission changes still revoke the panel immediately.
  private var verifyingVisibleGhost: Bool {
    guard case .rendered = lastRenderResult else { return false }
    return c.isCheckingPage && (!c.isGenerating || c.showingTemporaryReply) && c.isGhostVisible && c.config.isEnabled &&
      latest != nil && latest == c.activeSnapshot && detailPanel?.panel.isKeyWindow != true
  }

  private func syncKeyboard() {
    if verifyingVisibleGhost { return }
    let enabled = c.config.isEnabled && latest == c.activeSnapshot && detailPanel?.panel.isKeyWindow != true
    switch lastRenderResult {
    case .rendered(let truncated):
      keyboard.update(c, enabled: enabled, ghostRendered: true, isGhostTruncated: truncated)
    case .hidden:
      keyboard.update(c, enabled: enabled, ghostRendered: false, isGhostTruncated: false)
    }
  }

  private var tracking = false
  private var permissionState: [Bool] = []

  private func applyPreferences() {
    quickPollTask?.cancel()
    latest = nil
    lastRender = nil
    lastRenderResult = .hidden
    keyboard.stop()
    overlay?.hide()
    if tracking && c.config.isEnabled { tracker.recheckFocus() }
    tick()
  }

  private func poll(incomingHint: Bool = false) async {
    guard let snapshot = latest, snapshot.canSuggestInline, !c.isBusy,
          c.config.conversation.automaticSuggestions || c.isGhostVisible, !c.isDetailsOpen else { return }
    pollNumber &+= 1
    let started = pollNumber
    nextPoll = .distantFuture
    await c.pollCaptureIfNeeded(incomingHint: incomingHint)
    guard started == pollNumber, latest == snapshot, !Task.isCancelled else { return }
    // The window server can order a transient panel out without changing
    // the SwiftUI model. Re-present it only after a successful page check.
    if c.activeGhostText != nil, overlay?.isPresented == false { renderInline() }
    nextPoll = Date().addingTimeInterval(c.config.conversation.checkInterval)
    if c.awaitingDebounce {
      nextPoll = min(nextPoll, max(Date().addingTimeInterval(0.01), c.nextRequestDate))
    }
    scheduleTick()
  }

  private func scheduleTick() {
    timer?.invalidate()
    timer = nil
    guard suspendedUntil.isEmpty else { return }
    let waitingOnPermission = permissionState.contains(false)
    guard waitingOnPermission || (tracking && latest != nil) else { return }
    let canPoll = latest?.canSuggestInline == true && !c.isBusy && !c.isDetailsOpen &&
      (c.config.conversation.automaticSuggestions || c.isGhostVisible)
    let delay = canPoll ? min(1.5, max(0.01, nextPoll.timeIntervalSinceNow)) : 1.5
    timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    timer?.tolerance = min(0.075, delay * 0.05)
  }

  private func tick() {
    guard suspendedUntil.isEmpty else { return }
    defer { scheduleTick() }
    let ax = AXIsProcessTrusted()
    let sc = capture.hasScreenRecordingPermission()
    let shouldTrack = ax && sc && c.config.isEnabled
    if shouldTrack != tracking {
      tracking = shouldTrack
      if shouldTrack {
        tracker.start()
      } else {
        quickPollTask?.cancel()
        tracker.stop()
        latest = nil
        lastRender = nil
        lastRenderResult = .hidden
        overlay?.hide()
      }
    }
    if permissionState != [ax, sc] {
      permissionState = [ax, sc]
      session?.access = SystemAccess(accessibility: ax, recording: sc)
      RuntimeDiagnostics.record("DeviceControl", ax ? "Device Control granted" : "Enable Device Control (Accessibility) in System Settings.", issue: !ax)
      RuntimeDiagnostics.record("ScreenRecording", sc ? "Screen Recording granted" : "Enable Screen & System Audio Recording in System Settings.", issue: !sc)
    }
    c.setPermissionsRequired(accessibility: ax, screenRecording: sc)
    guard shouldTrack, let snapshot = latest else {
      keyboard.stop()
      return
    }
    if c.activeSnapshot == nil && quickPollTask == nil && !c.isBusy && !c.isDetailsOpen {
      tracker.recheckFocus()
      return
    }
    if snapshot.hasKeyboardFocus { keyboard.start() }
    if c.showingTemporaryReply, !c.isCheckingPage, Date() >= nextPoll {
      nextPoll = Date().addingTimeInterval(c.config.conversation.checkInterval)
      Task { [weak self] in await self?.c.checkIncomingWhileGenerating() }
    } else if Date() >= nextPoll && !c.isBusy && !c.isDetailsOpen {
      Task { [weak self] in await self?.poll() }
    }
  }

  private func render() {
    if nextPoll == .distantFuture && (!c.isBusy || c.showingTemporaryReply) && c.isGhostVisible && !c.isDetailsOpen {
      nextPoll = Date().addingTimeInterval(c.config.conversation.checkInterval)
      scheduleTick()
    }
    renderInline()
    if c.isDetailsOpen, let s = c.activeSnapshot {
      details().show(at: s.windowFrameAX)
    } else {
      detailPanel?.panel.orderOut(nil)
    }
  }

  private func renderInline() {
    if !verifyingVisibleGhost {
      if let snapshot = c.activeSnapshot, latest == snapshot, let text = c.activeGhostText {
        // Only delay a new bitmap. The editor stays uncovered, Tab stays
        // disarmed and page checks and generation proceed at their usual speed.
        if case .hidden = lastRenderResult, let deadline = draftTiming.deadline, deadline > .now {
          if deferredRender == nil {
            deferredRender = Task { @MainActor [weak self] in
              try? await Task.sleep(until: deadline, clock: .continuous)
              guard let self, !Task.isCancelled else { return }
              self.deferredRender = nil
              guard self.tracker.readLiveSnapshot()?.matchesComposer(self.latest) == true else { return }
              self.renderInline()
            }
          }
          syncKeyboard()
          return
        }
        let tabHint = detailPanel?.panel.isKeyWindow != true && keyboard.canHandleShortcuts(for: snapshot)
        if overlay?.isPresented != true || lastRender?.text != text || lastRender?.snapshot != snapshot ||
            lastRender?.image !== c.latestComposerPatch || lastRender?.tabHint != tabHint {
          let ghost = overlay ?? GhostTextOverlayPanel()
          overlay = ghost
          capture.onFirstComposerCapture = nil
          lastRenderResult = ghost.show(c, displays: tracker.currentDisplayDescriptors(), tabHintEnabled: tabHint)
          if case .rendered = lastRenderResult { lastRender = (text, snapshot, c.latestComposerPatch, tabHint) }
          else { lastRender = nil }
        }
      } else {
        lastRender = nil
        lastRenderResult = .hidden
        overlay?.hide()
      }
    }
    syncKeyboard()
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    tick()
    menu.removeAllItems()
    func label(_ text: String) {
      menu.addItem(withTitle: text, action: nil, keyEquivalent: "").isEnabled = false
    }
    func action(_ text: String, _ selector: Selector, _ icon: String? = nil, key: String = "",
                modifiers: NSEvent.ModifierFlags = .command, enabled: Bool = true, checked: Bool? = nil) {
      let entry = menu.addItem(withTitle: text, action: selector, keyEquivalent: key)
      entry.target = self
      if let icon { entry.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
      entry.keyEquivalentModifierMask = modifiers
      entry.isEnabled = enabled
      if let checked { entry.state = checked ? .on : .off }
    }

    let status: String
    if corruptedConfigOnLaunch && !c.config.isEnabled {
      status = "Settings reset · Review setup"
    } else if permissionState.contains(false) {
      status = "Setup needed"
    } else if c.showingTemporaryReply {
      status = "Local reply · Waiting for \(c.config.provider.title)"
    } else {
      switch c.status {
      case .paused: status = "Paused"
      case .idle: status = "Active"
      case .permissionsRequired: status = "Setup needed"
      case .watching(let app): status = app.displayName
      case .showingGhost:
        if case .rendered = lastRenderResult { status = "Reply ready" } else { status = "Waiting for textbox" }
      case .generating: status = "Generating reply…"
      case .error(let message): status = message
      }
    }
    label(cliBackend == nil ? "Simulation · " + status : status)
    if let summary = c.contextSummary {
      label(summary.label + (c.personalMessageCount > 0 ? " · \(c.personalMessageCount) style samples" : ""))
    }
    if permissionState.contains(false) || corruptedConfigOnLaunch && !c.config.isEnabled {
      action("Set Up…", #selector(openSetup), "slider.horizontal.3")
    }
    action(c.config.isEnabled ? "Pause Autospeak" : "Enable Autospeak", #selector(toggle),
           c.config.isEnabled ? "pause.circle" : "play.circle", enabled: c.config.isEnabled || !permissionState.contains(false))
    menu.addItem(.separator())
    let active = c.config.isEnabled && c.activeSnapshot != nil
    let provider = c.config.provider.title
    let refreshTitle = c.config.refreshesOnDevice ? "Refresh on This Mac" : "Refresh with " + provider
    action(refreshTitle, #selector(refresh), "arrow.clockwise", key: "r", modifiers: .option,
           enabled: active && (c.activeSnapshot?.canSuggestInline == true || c.isDetailsOpen && !c.config.refreshesOnDevice))
    action(c.isDetailsOpen ? "Close Details" : "More Details", #selector(showDetails), "text.bubble",
           key: "d", modifiers: .option, enabled: active)
    if c.pendingManualCopyReply != nil && !c.isDetailsOpen {
      action("Copy Last Suggestion", #selector(copyLastSuggestion), "doc.on.doc")
    }
    menu.addItem(.separator())
    action("Continue While Typing", #selector(toggleContinuation), checked: c.config.conversation.continueWhileTyping)
    if localBackend != nil, LocalModel.supported, LocalModel.installed {
      action("On-Device Replies", #selector(toggleLocal), checked: c.config.usesLocalModel)
      if !c.config.usesLocalModel {
        action("Temporary Local Replies", #selector(toggleTemporary), checked: c.config.temporaryLocalReplies)
      }
    }
    if c.config.conversation.automaticSuggestions {
      action("Prepare Recent Replies", #selector(togglePreparation), checked: c.config.conversation.prepareRecentReplies)
    }
    menu.addItem(.separator())
    action("Models…", #selector(openModels), "cpu")
    action("Clear Memory", #selector(clear), "eraser")
    action("Settings…", #selector(openSettings), "gearshape", key: ",")
    menu.addItem(.separator())
    action("Quit Autospeak", #selector(quit), key: "q")
  }

  @objc func toggleTemporary() {
    c.config.temporaryLocalReplies.toggle()
  }

  @objc func toggle() {
    c.config.isEnabled.toggle()
  }

  @objc func toggleContinuation() {
    c.config.conversation.continueWhileTyping.toggle()
  }

  @objc func togglePreparation() {
    c.config.conversation.prepareRecentReplies.toggle()
  }

  @objc func toggleLocal() {
    c.config.usesLocalModel.toggle()
  }

  @objc func showDetails() { Task { await c.handleKeyEvent(.keyD(modifiers: .option)) } }
  @objc func refresh() { Task { await c.handleKeyEvent(.keyR(modifiers: .option)) } }

  @objc func copyLastSuggestion() {
    guard let text = c.pendingManualCopyReply else { return }
    NSPasteboard.general.clearContents()
    if NSPasteboard.general.setString(text, forType: .string) { c.clearPendingManualCopy() }
  }

  @objc func clear() {
    localBackend?.unload()
    quickPollTask?.cancel()
    quickPollTask = nil
    latest = nil
    lastRenderResult = .hidden
    tracker.clearCachedFocus()
    overlay?.hide()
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

  @objc func openSettings() { presentSettings() }
  @objc private func openSetup() { presentSettings(.setup) }
  @objc private func openModels() { presentSettings(.models) }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    openSettings()
    return false
  }

  private func presentSettings(_ destination: SettingsPage? = nil) {
    let access = SystemAccess(accessibility: AXIsProcessTrusted(), recording: capture.hasScreenRecordingPermission())
    if let session {
      session.access = access
      if let destination { session.page = destination }
      if session.downloadTask == nil { session.local = .current }
    } else {
      let state = SettingsSession(
        config: c.config, page: destination ?? (access.ready ? .suggestions : .setup),
        access: access, local: .current, models: CodexModel.available(),
        requestAccessibility: { [weak self] in self?.tracker.requestAccessibilityPermissionIfNeeded() },
        requestRecording: { [weak self] in self?.capture.requestScreenRecordingPermission() },
        demo: { [weak self] in self?.demo() }, clear: { [weak self] in self?.clear() })
      session = state
      SettingsWindow.installCommands(target: self)
    }
    if settings == nil, let session {
      settings = SettingsWindow.make(c, session: session)
      settings?.delegate = self
    }
    NSApp.activate()
    settings?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, settings === window else { return }
    // A closed SwiftUI tree would keep observing each chat update. Keep
    // settings edits and any active model download in the smaller session.
    settings = nil
    session?.resetCheck()
  }

  @objc func quit() {
    clear()
    keyboard.shutdown()
    tracker.stop()
    NSApp.terminate(nil)
  }
}
