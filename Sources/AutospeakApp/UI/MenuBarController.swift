import AutospeakCore
import Combine
import SwiftUI

enum ConfigStore {
  static let key = "AutospeakConfig"

  struct Startup {
    let config: AutospeakConfig
    let setup: SetupLaunch
    let corruptedSavedData: Bool
  }

  static func load(_ defaults: UserDefaults = .standard, simulated: Bool = false) -> Startup {
    // Use one read for the profile and the decision to start first-run setup.
    let value = defaults.object(forKey: key)
    let saved = (value as? Data).flatMap { try? JSONDecoder().decode(AutospeakConfig.self, from: $0) }
    let corrupted = value != nil && saved == nil
    let setup = SetupLaunch(saved: value != nil, corrupted: corrupted,
                            started: defaults.bool(forKey: SetupLaunch.startedKey), simulated: simulated)
    var config = saved ?? AutospeakConfig()
    if corrupted { config.attachScreenshotForDetails = false }
    if corrupted || setup.needsSetup { config.isEnabled = false }
    return Startup(config: config, setup: setup, corruptedSavedData: corrupted)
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

struct MenuTickSchedule {
  private(set) var deadline: Date?
  private var heartbeat: Date?
  private var nextIdleCheck = Date.distantPast

  struct ChatDemand {
    let needsHeartbeat: Bool
    let wantsTranscript: Bool
    let canPoll: Bool

    init(hasActiveSnapshot: Bool, canSuggestInline: Bool, needsInlineCheck: Bool,
         busy: Bool, detailsOpen: Bool, temporaryReply: Bool, checkingPage: Bool) {
      // Keep recovery alive during a focus transition or an in-flight operation.
      needsHeartbeat = !hasActiveSnapshot || needsInlineCheck || busy || detailsOpen
      wantsTranscript = canSuggestInline && needsInlineCheck && !detailsOpen
      canPoll = wantsTranscript && (!busy || temporaryReply && !checkingPage)
    }
  }

  // An unchanged AX read can also retry the keyboard tap and check permissions.
  // Keep bursts of AX notifications from triggering repeated permission queries.
  func needsIdleCheck(now: Date) -> Bool {
    deadline == nil && now >= nextIdleCheck
  }

  mutating func checkedAccess(now: Date) {
    nextIdleCheck = now.addingTimeInterval(1.5)
  }

  static func needsPermissionPolling(
    permissionsMissing: Bool, enabled: Bool,
    windows: @autoclosure () -> [(isVisible: Bool, isMiniaturized: Bool)]
  ) -> Bool {
    permissionsMissing && (enabled || windows().contains { $0.isVisible && !$0.isMiniaturized })
  }

  mutating func update(now: Date, chat: ChatDemand?, waitingOnPermission: Bool,
                       guidingPermission: Bool, nextPoll: Date) -> Bool {
    let active = waitingOnPermission || chat?.needsHeartbeat == true
    let canPoll = chat?.canPoll == true
    let interval = guidingPermission && !canPoll ? 0.6 : 1.5
    return update(now: now, heartbeatInterval: active ? interval : nil, nextPoll: canPoll ? nextPoll : nil)
  }

  /// Retain the heartbeat until a tick consumes it. Poll deadlines can move in either direction.
  mutating func update(now: Date, heartbeatInterval: TimeInterval?, nextPoll: Date?) -> Bool {
    let previous = deadline
    guard let heartbeatInterval else {
      consume()
      return previous != nil
    }
    let limit = now.addingTimeInterval(heartbeatInterval)
    let heartbeat = min(self.heartbeat ?? limit, limit)
    self.heartbeat = heartbeat
    deadline = min(heartbeat, nextPoll ?? .distantFuture)
    return deadline != previous
  }

  func fireDelay(now: Date) -> TimeInterval? {
    deadline.map { max(0.01, $0.timeIntervalSince(now)) }
  }

  mutating func consume() {
    deadline = nil
    heartbeat = nil
  }
}

@MainActor final class MenuPermissionRecovery {
  private(set) var access: SystemAccess?
  private(set) var tracking = false
  private var reading: UInt64 = 0

  func suspend() {
    reading &+= 1
    tracking = false
  }

  // Tracking can synchronously publish focus changes and reschedule the menu.
  // Reference state keeps those callbacks outside a mutable value access.
  @discardableResult
  func apply(_ access: SystemAccess, coordinator: AutospeakCoordinator,
             guide: @autoclosure () -> SetupGuide?, session: @autoclosure () -> SettingsSession?,
             startTracking: () -> Void, stopTracking: () -> Void,
             record: (StaticString, StaticString) -> Void) -> Bool {
    reading &+= 1
    let shouldTrack = access.ready && coordinator.config.isEnabled
    if shouldTrack != tracking {
      tracking = shouldTrack
      let started = reading
      if shouldTrack { startTracking() } else { stopTracking() }
      // A synchronous recheck owns the newer decision.
      guard started == reading else { return tracking }
    }
    // Settings takes its own reading when it opens. Reconcile that snapshot
    // on every check, even if the menu saw the same result on its last poll.
    let changed = self.access != access
    self.access = access
    if let guide = guide() {
      guide.updateAccess(access)
    } else if let session = session(), session.access != access {
      session.access = access
    }
    guard self.access == access else { return tracking }
    if changed {
      record("DeviceControl", access.accessibility ? "Device Control granted" : "Enable Device Control (Accessibility) in System Settings.")
      record("ScreenRecording", access.recording ? "Screen Recording granted" : "Enable Screen & System Audio Recording in System Settings.")
    }
    coordinator.setPermissionsRequired(accessibility: access.accessibility, screenRecording: access.recording)
    return tracking
  }

  func needsPolling(enabled: Bool,
                    windows: @autoclosure () -> [(isVisible: Bool, isMiniaturized: Bool)]) -> Bool {
    MenuTickSchedule.needsPermissionPolling(permissionsMissing: access?.ready == false,
                                           enabled: enabled, windows: windows())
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
  private var corruptedConfigOnLaunch: Bool
  private var needsSetup: Bool
  private var setupWindow: SetupWindow?
  private var guide: SetupGuide?
  private var permissionDrag: PermissionDragGuide?
  private let setupRelaunch = SetupRelaunch()
  private var firstRunTip: NSPopover?
  private lazy var helpMenu = MenuHelp()
  private var memoryPressure: DispatchSourceMemoryPressure?
  private let chatSession = ChatSessionMonitor()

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
    guard let self, !self.chatSession.isSuspended else {
      delivery.acceptedKey?.cancel()
      return
    }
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
      TextInsertionService(tracker: self.tracker, acceptedKey: $0)
    }
    await self.c.handleKeyEvent(
      delivery.event,
      expectedToken: delivery.expectedToken,
      expectedDetailsSession: delivery.expectedDetailsSession,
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
  private let pollClock = ElapsedClock()
  private var tickSchedule = MenuTickSchedule()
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
  private var lastRender: (text: String, snapshot: FocusedComposerSnapshot, image: CGImage?, tabHint: Bool, maxCharacters: Int)?

  init(mock: MockSuggestionBackend? = nil, requestPermissionsOnLaunch: Bool = false) {
    Task.detached(priority: .utility) { CodexBackend.reapStaleTempDirectories() }
    let loaded = ConfigStore.load(simulated: mock != nil)
    needsSetup = loaded.setup.needsSetup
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
    chatSession.onChange = { [weak self] suspended in self?.sessionChanged(suspended: suspended) }
    let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
    pressure.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let event = self.memoryPressure?.data, !event.isEmpty else { return }
        let elevated = !event.intersection([.warning, .critical]).isEmpty
        self.c.setMemoryPressure(elevated)
        self.localBackend?.setMemoryPressure(elevated)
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
      let previewOnly = value.changesOnlyPreviewLength(from: activeConfigBox)
      activeConfigBox = value
      self?.cliBackend?.updateConfig(value)
      self?.localBackend?.updateConfig(value)
      ConfigStore.save(value)
      if previewOnly { return }
      self?.nextPoll = .distantPast
      // Published properties call their subscribers before the new value is installed.
      DispatchQueue.main.async { [weak self] in
        guard let self, self.c.config == value || self.c.config.changesOnlyPreviewLength(from: value) else { return }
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
    tracker.onStableFocus = { [weak self] in
      guard let self, self.permissionRecovery.tracking, let snapshot = self.latest,
            self.tickSchedule.needsIdleCheck(now: self.pollClock.now) else { return }
      // The successful AX read already checked Accessibility access.
      guard self.chatDemand?.needsHeartbeat == false, self.capture.hasScreenRecordingPermission() else {
        self.tick()
        return
      }
      self.tickSchedule.checkedAccess(now: self.pollClock.now)
      if snapshot.hasKeyboardFocus { self.keyboard.start() }
    }
    tracker.onSnapshotChange = { [weak self] snapshot in
      guard let self, !self.chatSession.isSuspended else { return }
      guard let snapshot else {
        self.dropFocus(appSwitch: false)
        // Finish any synchronous focus reset before stopping the tracker.
        if self.permissionRecovery.tracking && !AXIsProcessTrusted() {
          DispatchQueue.main.async { [weak self] in self?.tick() }
        }
        return
      }
      // Layout can settle after the text event. Move an already drawn suffix
      // in place without ordering the panel out or postponing the next poll.
      if let rendered = self.lastRender, snapshot.draft != nil,
         snapshot.caretFrameAX != rendered.snapshot.caretFrameAX, snapshot.draft == rendered.snapshot.draft,
         self.latest == rendered.snapshot, self.c.activeSnapshot == rendered.snapshot,
         self.c.activeGhostText == rendered.text, self.overlay?.isPresented == true,
         self.quickPollTask == nil, self.deferredRender == nil, !self.c.isBusy,
         AXIsProcessTrusted(), self.capture.hasScreenRecordingPermission(),
         self.c.moveVisibleDraftCaret(to: snapshot) {
        self.latest = snapshot
        self.keyboard.update(self.c, enabled: false, ghostRendered: false, isGhostTruncated: false,
                             transitioningTo: snapshot)
        self.renderInline()
        return
      }
      let firstVisit = self.latest?.focusToken != snapshot.focusToken
      let keepPreview = self.c.canKeepPreview(whenFocusing: snapshot) &&
        self.lastRender?.snapshot == self.c.activeSnapshot && self.lastRender?.text == self.c.activeGhostText
      self.latest = snapshot
      self.quickPollTask?.cancel()
      self.quickPollTask = nil
      // Leave a recovery check even if a Tab insertion is still finishing.
      self.pollNumber &+= 1
      self.nextPoll = self.pollClock.now.addingTimeInterval(self.c.config.conversation.checkInterval)
      self.keyboard.update(self.c, enabled: false, ghostRendered: false, isGhostTruncated: false,
                           transitioningTo: snapshot)
      if !keepPreview {
        if self.lastRender != nil { self.c.inlineReplyWillHide() }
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
        self.tickSchedule.checkedAccess(now: self.pollClock.now)
        if snapshot.hasKeyboardFocus { self.keyboard.start() } else { self.keyboard.stop() }
        await self.c.handleFocusUpdate(snapshot)
        guard !Task.isCancelled, snapshot.canSuggestInline, self.c.needsInlineCheck, self.latest == snapshot,
              !keepPreview || (!self.c.isBusy && !self.c.isGhostVisible) else { return }
        let prewarm = firstVisit && self.c.shouldPrewarmLocalModel
        if prewarm { self.localBackend?.prewarm() }
        // AX notifications are coalesced. The coordinator applies the selected typing pause.
        await self.poll()
        if firstVisit, !prewarm, self.latest == snapshot, self.c.awaitingDebounce,
           self.c.shouldPrewarmLocalModel { self.localBackend?.prewarm() }
      }
    }
    tracker.needsTranscriptCheck = { [weak self] in self?.chatDemand?.wantsTranscript == true }
    tracker.onTranscriptChange = { [weak self] in
      guard let self, let snapshot = self.latest else { return }
      Task { [weak self] in
        guard let self, self.latest == snapshot, self.chatDemand?.wantsTranscript == true else { return }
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
    if needsSetup {
      presentGuide(.firstRun, skipWelcome: loaded.setup.skipWelcome)
    } else if permissionState?.ready == false {
      if mock == nil { presentGuide(.repair) } else { presentSettings(.setup) }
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

  private func sessionChanged(suspended: Bool) {
    guard suspended else { tick(); return }
    timer?.invalidate()
    timer = nil
    tickSchedule.consume()
    permissionRecovery.suspend()
    tracker.stop()
    dropFocus(appSwitch: false)
    detailPanel?.panel.orderOut(nil)
    permissionDrag?.dismiss()
    localBackend?.unload()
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

  private let permissionRecovery = MenuPermissionRecovery()
  private var permissionState: SystemAccess? { permissionRecovery.access }

  private func applyPreferences() {
    quickPollTask?.cancel()
    latest = nil
    lastRender = nil
    lastRenderResult = .hidden
    keyboard.stop()
    overlay?.hide()
    if permissionRecovery.tracking && c.config.isEnabled { tracker.recheckFocus() }
    tick()
  }

  private func poll(incomingHint: Bool = false) async {
    guard let snapshot = latest, snapshot.canSuggestInline, !c.isBusy,
          c.needsInlineCheck, !c.isDetailsOpen else { return }
    pollNumber &+= 1
    let started = pollNumber
    nextPoll = .distantFuture
    await c.pollCaptureIfNeeded(incomingHint: incomingHint)
    guard started == pollNumber, latest == snapshot, !Task.isCancelled else { return }
    // The window server can order a transient panel out without changing
    // the SwiftUI model. Re-present it only after a successful page check.
    if c.activeGhostText != nil, overlay?.isPresented == false { renderInline() }
    let now = pollClock.now
    nextPoll = now.addingTimeInterval(c.config.conversation.checkInterval)
    if c.awaitingDebounce {
      nextPoll = min(nextPoll, now.addingTimeInterval(max(0.01, c.nextRequestDelay)))
    }
    scheduleTick()
  }

  private var chatDemand: MenuTickSchedule.ChatDemand? {
    guard permissionRecovery.tracking, let latest, !chatSession.isSuspended, c.config.isEnabled else { return nil }
    return .init(hasActiveSnapshot: c.activeSnapshot != nil, canSuggestInline: latest.canSuggestInline,
                 needsInlineCheck: c.needsInlineCheck, busy: c.isBusy, detailsOpen: c.isDetailsOpen,
                 temporaryReply: c.showingTemporaryReply, checkingPage: c.isCheckingPage)
  }

  private func scheduleTick() {
    guard !chatSession.isSuspended else { return }
    let now = pollClock.now
    let waitingOnPermission = permissionRecovery.needsPolling(
      enabled: c.config.isEnabled,
      windows: [setupWindow, settings].compactMap { window in
        guard let window else { return nil }
        return (isVisible: window.isVisible, isMiniaturized: window.isMiniaturized)
      })
    let demand = chatDemand
    if demand?.wantsTranscript != true { tracker.cancelTranscriptCheck() }
    guard tickSchedule.update(now: now, chat: demand, waitingOnPermission: waitingOnPermission,
                              guidingPermission: guide?.stage.permission != nil, nextPoll: nextPoll) else { return }
    timer?.invalidate()
    timer = nil
    guard let delay = tickSchedule.fireDelay(now: pollClock.now) else { return }
    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] fired in
      let firedID = ObjectIdentifier(fired)
      MainActor.assumeIsolated {
        guard let self, self.timer.map(ObjectIdentifier.init) == firedID else { return }
        self.timer = nil
        self.tickSchedule.consume()
        self.tick()
      }
    }
    timer.tolerance = min(0.075, delay * 0.05)
    self.timer = timer
    RunLoop.main.add(timer, forMode: .default)
  }

  private func tick() {
    guard !chatSession.isSuspended else { return }
    defer { scheduleTick() }
    let ax = AXIsProcessTrusted()
    let sc = capture.hasScreenRecordingPermission()
    tickSchedule.checkedAccess(now: pollClock.now)
    let shouldTrack = permissionRecovery.apply(.init(accessibility: ax, recording: sc), coordinator: c,
      guide: guide, session: session, startTracking: { tracker.start() }, stopTracking: {
        quickPollTask?.cancel()
        tracker.stop()
        latest = nil
        lastRender = nil
        lastRenderResult = .hidden
        overlay?.hide()
      }, record: { RuntimeDiagnostics.record($0, $1) })
    guard shouldTrack, let snapshot = latest else {
      keyboard.stop()
      return
    }
    if c.activeSnapshot == nil && quickPollTask == nil && !c.isBusy && !c.isDetailsOpen {
      tracker.recheckFocus()
      return
    }
    if snapshot.hasKeyboardFocus { keyboard.start() }
    let now = pollClock.now
    guard now >= nextPoll, chatDemand?.canPoll == true else { return }
    // Reserve the retry before queuing work so this tick cannot enqueue it twice.
    nextPoll = now.addingTimeInterval(c.config.conversation.checkInterval)
    if c.showingTemporaryReply {
      Task { [weak self] in
        guard let self, self.latest == snapshot, self.c.showingTemporaryReply else { return }
        await self.c.checkIncomingWhileGenerating()
        if self.latest == snapshot, !self.c.isBusy, !self.c.isGhostVisible {
          await self.poll(incomingHint: true)
        }
      }
    } else {
      Task { [weak self] in
        guard let self, self.latest == snapshot else { return }
        await self.poll()
      }
    }
  }

  private func render() {
    guard !chatSession.isSuspended else { return }
    if nextPoll == .distantFuture && (!c.isBusy || c.showingTemporaryReply) && c.isGhostVisible && !c.isDetailsOpen {
      nextPoll = pollClock.now.addingTimeInterval(c.config.conversation.checkInterval)
    }
    // A manual reply can appear or be dismissed without any AX focus change.
    scheduleTick()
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
        let maxCharacters = c.config.maxGhostTextCharacters
        if overlay?.isPresented != true || lastRender?.text != text || lastRender?.snapshot != snapshot ||
            lastRender?.image !== c.latestComposerPatch || lastRender?.tabHint != tabHint ||
            lastRender?.maxCharacters != maxCharacters {
          let ghost = overlay ?? GhostTextOverlayPanel()
          overlay = ghost
          capture.onFirstComposerCapture = nil
          lastRenderResult = ghost.show(c, displays: tracker.currentDisplayDescriptors(), tabHintEnabled: tabHint)
          if case .rendered = lastRenderResult { lastRender = (text, snapshot, c.latestComposerPatch, tabHint, maxCharacters) }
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
                modifiers: NSEvent.ModifierFlags = .command, enabled: Bool = true, checked: Bool? = nil,
                detailsSession: AutospeakCoordinator.DetailsSession? = nil) {
      let entry = menu.addItem(withTitle: text, action: selector, keyEquivalent: key)
      entry.target = self
      entry.representedObject = detailsSession
      if let icon { entry.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
      entry.keyEquivalentModifierMask = modifiers
      entry.isEnabled = enabled
      if let checked { entry.state = checked ? .on : .off }
    }

    let status: String
    if chatSession.waitingForUnlockOnly {
      status = "Paused after screen lock"
    } else if corruptedConfigOnLaunch && !c.config.isEnabled {
      status = "Settings reset · Run Setup"
    } else if needsSetup || permissionState?.ready == false {
      status = "Setup needed"
    } else if c.awaitingReplyVerification {
      status = "Waiting for chat to load"
    } else if c.showingTemporaryReply {
      status = "Local reply · Waiting for \(c.config.provider.title)"
    } else if c.showingLocalFallback {
      status = "Local reply · \(c.config.provider.title) failed"
    } else {
      switch c.status {
      case .paused: status = "Paused"
      case .idle: status = "Active"
      case .permissionsRequired: status = "Setup needed"
      case .watching(let app):
        let reason = latest == c.activeSnapshot ? c.inlineWaitReason : nil
        status = app.displayName + (reason.map { " · " + $0.label } ?? "")
      case .showingGhost:
        if case .rendered = lastRenderResult { status = "Reply ready" } else { status = "Waiting for message field" }
      case .generating: status = "Generating reply…"
      case .error(let message): status = message
      }
    }
    label(cliBackend == nil ? "Simulation · " + status : status)
    if chatSession.waitingForUnlockOnly {
      action("Resume After Unlock", #selector(resumeAfterUnlock), "lock.open")
    }
    if c.showingLocalFallback, let message = c.lastErrorMessage { label(message) }
    if needsSetup {
      action("Set Up Autospeak…", #selector(openSetup), "slider.horizontal.3", key: ",")
      menu.addItem(helpMenu.item)
      menu.addItem(.separator())
      action("Quit Autospeak", #selector(quit), key: "q")
      return
    }
    if let summary = c.contextSummary {
      let count = c.personalMessageCount
      let samples = count == 1 ? "1 style sample" : "\(count) style samples"
      label(summary.label + (count > 0 ? " · " + samples : ""))
    }
    if permissionState?.ready == false || corruptedConfigOnLaunch && !c.config.isEnabled {
      action("Set Up Autospeak…", #selector(openSetup), "slider.horizontal.3")
    }
    action(c.config.isEnabled ? "Pause Autospeak" : "Enable Autospeak", #selector(toggle),
           c.config.isEnabled ? "pause.circle" : "play.circle", enabled: c.config.isEnabled || permissionState?.ready != false)
    menu.addItem(.separator())
    let active = c.config.isEnabled && c.activeSnapshot != nil
    let provider = c.config.provider.title
    let refreshTitle = c.config.refreshesOnDevice ? "Refresh Locally" : "Refresh with " + provider
    let detailsSession = c.detailsSession
    action(refreshTitle, #selector(refresh(_:)), "arrow.clockwise", key: "r", modifiers: .option,
           enabled: active && (c.activeSnapshot?.canSuggestInline == true || detailsSession.isOpen && !c.config.refreshesOnDevice),
           detailsSession: detailsSession)
    action(detailsSession.isOpen ? "Close Details" : "More Details", #selector(showDetails(_:)), "text.bubble",
           key: "d", modifiers: .option, enabled: active, detailsSession: detailsSession)
    if c.pendingManualCopyReply != nil && !c.isDetailsOpen {
      action("Copy Last Suggestion", #selector(copyLastSuggestion), "doc.on.doc")
    }
    menu.addItem(.separator())
    action("Continue While Typing", #selector(toggleContinuation), checked: c.config.conversation.continueWhileTyping)
    if localBackend != nil, LocalModel.supported, LocalModel.installed {
      action("On-Device Inline Replies", #selector(toggleLocal), checked: c.config.usesLocalModel)
      if c.config.usesToolForInlineReplies {
        action("Temporary Local Replies", #selector(toggleTemporary), checked: c.config.temporaryLocalReplies)
      }
    }
    if c.config.conversation.automaticSuggestions {
      action("Prepare Replies in the Background", #selector(togglePreparation), checked: c.config.conversation.prepareRecentReplies)
    }
    menu.addItem(.separator())
    action("Models…", #selector(openModels), "cpu")
    action("Clear Memory", #selector(clear), "eraser")
    action("Settings…", #selector(openSettings), "gearshape", key: ",")
    menu.addItem(helpMenu.item)
    menu.addItem(.separator())
    action("Quit Autospeak", #selector(quit), key: "q")
  }

  @objc private func resumeAfterUnlock() {
    chatSession.resumeAfterLock()
  }

  @objc func toggleTemporary() {
    c.config.temporaryLocalReplies.toggle()
  }

  @objc func toggle() {
    if needsSetup { openSetup(); return }
    c.config.isEnabled.toggle()
  }

  @objc func toggleContinuation() {
    c.config.conversation.continueWhileTyping.toggle()
  }

  @objc func togglePreparation() {
    c.config.conversation.prepareRecentReplies.toggle()
  }

  @objc func toggleLocal() {
    c.config.setInlineRoute(onDevice: !c.config.usesLocalModel)
  }

  @objc func showDetails(_ sender: NSMenuItem) {
    guard let session = sender.representedObject as? AutospeakCoordinator.DetailsSession else { return }
    if session.isOpen { c.closeDetails(in: session) }
    else { Task { await c.handleKeyEvent(.keyD(modifiers: .option), expectedDetailsSession: session) } }
  }

  @objc func refresh(_ sender: NSMenuItem) {
    guard let session = sender.representedObject as? AutospeakCoordinator.DetailsSession else { return }
    Task { await c.handleKeyEvent(.keyR(modifiers: .option), expectedDetailsSession: session) }
  }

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
    scheduleTick()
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
  @objc private func openSetup() {
    if needsSetup {
      presentGuide(.firstRun, skipWelcome: UserDefaults.standard.bool(forKey: SetupLaunch.startedKey))
    } else {
      presentGuide(permissionState?.ready == false ? .repair : .edit)
    }
  }
  @objc private func openModels() { presentSettings(.models) }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    openSettings()
    return false
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    if guide != nil || settings != nil { tick() }
  }

  private func settingsSession(_ destination: SettingsPage? = nil) -> SettingsSession {
    let access = SystemAccess(accessibility: AXIsProcessTrusted(), recording: capture.hasScreenRecordingPermission())
    if let session {
      session.access = access
      if let destination { session.page = destination }
      session.refreshLocalStatus()
      return session
    }
    let state = SettingsSession(
      config: c.config, page: destination ?? (access.ready ? .suggestions : .setup),
      access: access, local: .current, models: nil,
      requestAccessibility: { [weak self] in self?.tracker.requestAccessibilityPermissionIfNeeded() },
      requestRecording: { [weak self] in self?.capture.requestScreenRecordingPermission() },
      showPermissionGuide: { [weak self] in self?.showPermissionGuide($0, app: Bundle.main.bundleURL) },
      demo: { [weak self] in self?.demo() }, clear: { [weak self] in self?.clear() },
      setup: { [weak self] in self?.openSetup() },
      localModelVerified: { [weak self] in self?.c.localModelVerified() },
      signedIn: { [weak self] in self?.c.providerVerified($0, signedIn: true) })
    session = state
    SettingsWindow.installCommands(target: self)
    return state
  }

  private func showPermissionGuide(_ permission: MacPermission, app: URL) {
    guard app.isFileURL, app.pathExtension == "app" else { return }
    if permissionDrag == nil { permissionDrag = PermissionDragGuide() }
    permissionDrag?.show(permission, app: app) { [weak self] in
      guard let self, let window = self.setupWindow ?? self.settings, window.isVisible,
            !window.isMiniaturized, window.attachedSheet == nil else { return false }
      if let guide = self.guide {
        return guide.stage.permission == permission && !guide.recovering
      }
      guard let session = self.session else { return false }
      return session.page == .setup && !permission.granted(in: session.access)
    }
  }

  private func presentGuide(_ purpose: SetupGuide.Purpose, skipWelcome: Bool = false) {
    if setupWindow == nil {
      settings?.orderOut(nil)
      let state = settingsSession()
      let asked = purpose == .firstRun
        ? Set((UserDefaults.standard.stringArray(forKey: SetupLaunch.requestedKey) ?? []).compactMap(MacPermission.init))
        : Set(MacPermission.allCases)
      let guide = SetupGuide(config: c.config, session: state, purpose: purpose, skipWelcome: skipWelcome, asked: asked,
        relaunch: { [weak self] in await self?.relaunch($0) ?? false },
        resetPermission: { permission in await PermissionReset.run(permission) },
        onShowDragGuide: { [weak self] in self?.showPermissionGuide($0, app: $1) },
        onRequest: { permission in
          guard purpose == .firstRun else { return }
          let saved = UserDefaults.standard.stringArray(forKey: SetupLaunch.requestedKey) ?? []
          UserDefaults.standard.set(Array(Set(saved + [permission.rawValue])).sorted(), forKey: SetupLaunch.requestedKey)
        },
        onGranted: { [weak self] in
          self?.permissionDrag?.dismiss()
          // Show the next step beside System Settings without taking keyboard focus.
          guard let window = self?.setupWindow, window.isVisible, !NSApp.isActive else { return }
          window.orderFrontRegardless()
        },
        onStart: { UserDefaults.standard.set(true, forKey: SetupLaunch.startedKey) },
        onRecheck: { [weak self] in
          self?.tick()
          if self?.guide?.stage == .apps { self?.session?.refreshLocalStatus() }
        },
        onFinish: { [weak self] proposal in
          guard let self else { return }
          if purpose != .repair {
            let config = self.guide?.applying(to: self.c.config) ?? proposal
            self.needsSetup = false
            self.corruptedConfigOnLaunch = false
            if config != self.c.config {
              self.c.config = config
              state.selection = CLISelection(config, models: state.models)
              state.resetCheck()
            }
            UserDefaults.standard.removeObject(forKey: SetupLaunch.startedKey)
            UserDefaults.standard.removeObject(forKey: SetupLaunch.requestedKey)
          }
          self.setupWindow?.close()
          if purpose == .firstRun {
            if self.c.shouldLoadLocalModelAfterSetup { self.localBackend?.prewarm() }
            self.showFirstRunTip()
          }
        }, onClose: { [weak self] in self?.setupWindow?.close() })
      self.guide = guide
      let window = SetupWindow.make(guide)
      window.delegate = self
      setupWindow = window
    }
    NSApp.activate()
    setupWindow?.makeKeyAndOrderFront(nil)
    tick()
  }

  private func relaunch(_ app: URL) async -> Bool {
    await setupRelaunch.run { [weak self] in
      let options = NSWorkspace.OpenConfiguration()
      options.createsNewApplicationInstance = true
      guard (try? await NSWorkspace.shared.openApplication(at: app, configuration: options)) != nil else { return false }
      self?.quit()
      return true
    }
  }

  private func showFirstRunTip() {
    guard let button = item.button, button.window?.isVisible == true else { return }
    let popover = NSPopover()
    popover.behavior = .transient
    popover.contentViewController = NSHostingController(rootView: FirstRunTip(
      automatic: c.config.conversation.automaticSuggestions,
      close: { [weak popover] in popover?.close() },
      settings: { [weak self, weak popover] in popover?.close(); self?.openSettings() }))
    firstRunTip = popover
    NotificationCenter.default.publisher(for: NSPopover.didCloseNotification, object: popover)
      .first().sink { [weak self] _ in self?.firstRunTip = nil }.store(in: &subscriptions)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
  }

  private func presentSettings(_ destination: SettingsPage? = nil) {
    if setupWindow != nil || needsSetup {
      openSetup()
      return
    }
    let session = settingsSession(destination)
    if settings == nil {
      settings = SettingsWindow.make(c, session: session)
      settings?.delegate = self
    }
    NSApp.activate()
    settings?.makeKeyAndOrderFront(nil)
    tick()
  }

  func windowDidMiniaturize(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
          window === setupWindow || window === settings else { return }
    scheduleTick()
  }

  func windowDidDeminiaturize(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
          window === setupWindow || window === settings else { return }
    tick()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    sender !== setupWindow || guide?.recovering != true
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    if window === setupWindow {
      guide?.cancelConfirmation()
      permissionDrag?.dismiss()
      permissionDrag = nil
      setupWindow = nil
      guide = nil
      settings?.makeKeyAndOrderFront(nil)
      scheduleTick()
      return
    }
    guard settings === window else { return }
    permissionDrag?.dismiss()
    permissionDrag = nil
    // A closed SwiftUI tree would keep observing each chat update. Keep
    // settings edits and any active model download in the smaller session.
    settings = nil
    session?.resetCheck()
    scheduleTick()
  }

  @objc func quit() {
    clear()
    keyboard.shutdown()
    tracker.stop()
    NSApp.terminate(nil)
  }
}
