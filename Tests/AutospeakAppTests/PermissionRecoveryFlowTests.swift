import AutospeakCore
import XCTest
@testable import AutospeakApp

@MainActor private final class RecoveryServices: SuggestionBackend, WindowContextCapturing, TextInserting {
  var requests = 0
  var captures = 0
  var onRequest: (() -> Void)?
  var pending: CheckedContinuation<SuggestionBundle, Never>?

  func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
    requests += 1
    if let onRequest {
      return await withCheckedContinuation {
        pending = $0
        onRequest()
      }
    }
    return .init(suggestions: [.init(text: "Tuesday works for me", tone: "")])
  }

  func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
    captures += 1
    XCTAssertFalse(includePNGData)
    return .init(transcript: "Would Tuesday work?",
                 page: .init(messages: [.init("Would Tuesday work?", author: .other, id: "incoming")]))
  }

  func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
    XCTFail("Permission recovery must not insert text")
    return false
  }
}

@MainActor private final class RecoveryFlow {
  let services = RecoveryServices()
  let recovery = MenuPermissionRecovery()
  let coordinator: AutospeakCoordinator
  let session: SettingsSession
  var guide: SetupGuide?
  var schedule = MenuTickSchedule()
  var now = Date(timeIntervalSinceReferenceDate: 1_000)
  var windows: [(isVisible: Bool, isMiniaturized: Bool)] = []
  var events: [String] = []
  var onStart: (() -> Void)?
  var onStop: (() -> Void)?
  var onGranted: (() -> Void)?

  init(enabled: Bool, setup: Bool = true) {
    var config = AutospeakConfig(isEnabled: enabled, debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
    config.conversation.automaticSuggestions = false
    config.conversation.prepareRecentReplies = false
    coordinator = AutospeakCoordinator(config: config, backend: services, capturer: services, inserter: services)
    session = SettingsSession(config: config, page: .setup,
      access: .init(accessibility: true, recording: true), local: .ready, models: [],
      requestAccessibility: { XCTFail("Unexpected permission request") },
      requestRecording: { XCTFail("Unexpected permission request") })
    if setup { attachGuide() }
  }

  func attachGuide(onRecheck: @escaping () -> Void = {}) {
    guide = SetupGuide(config: coordinator.config, session: session, purpose: .repair, appURL: nil,
      resolve: { _, _ in nil }, openURL: { _ in XCTFail("Unexpected settings link"); return false },
      onGranted: { [weak self] in
        self?.events.append("granted")
        self?.onGranted?()
      }, onRecheck: onRecheck, onFinish: { _ in XCTFail("Recovery must not finish setup automatically") })
  }

  @discardableResult
  func read(_ access: SystemAccess) -> Bool {
    schedule.checkedAccess(now: now)
    defer { reschedule() }
    return recovery.apply(access, coordinator: coordinator, guide: guide, session: session,
      startTracking: { self.events.append("start"); self.onStart?() },
      stopTracking: { self.events.append("stop"); self.onStop?() },
      record: { self.events.append("\($0): \($1)") })
  }

  func reschedule() {
    _ = schedule.update(now: now, chat: nil,
      waitingOnPermission: recovery.needsPolling(enabled: coordinator.config.isEnabled, windows: windows),
      guidingPermission: guide?.stage.permission != nil, nextPoll: .distantFuture)
  }
}

@MainActor final class PermissionRecoveryFlowTests: XCTestCase {
  private let ready = SystemAccess(accessibility: true, recording: true)
  private let missing = SystemAccess(accessibility: false, recording: false)
  private let grantedDiagnostics = ["DeviceControl: Device Control granted", "ScreenRecording: Screen Recording granted"]

  private func snapshot() -> FocusedComposerSnapshot {
    .init(bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Friend", windowID: 42,
      windowFrameAX: CGRect(x: 0, y: 0, width: 600, height: 400),
      inputFrameAX: CGRect(x: 90, y: 340, width: 480, height: 30), axRole: "AXTextField",
      isSecureField: false, isEmpty: true, placeholderValue: "iMessage", processID: 1234)
  }

  private func load071Profile(automaticCLI: Bool = false) throws -> (AutospeakConfig, UserDefaults, Data) {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Fixtures/Settings-0.7.1.json")
    var bytes = try Data(contentsOf: file)
    if automaticCLI {
      // Change only keys present in the legacy format, without adding current defaults.
      var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
      legacy["isEnabled"] = true
      legacy["localInline"] = false
      var conversation = try XCTUnwrap(legacy["conversationPreferences"] as? [String: Any])
      conversation["automaticSuggestions"] = true
      legacy["conversationPreferences"] = conversation
      bytes = try JSONSerialization.data(withJSONObject: legacy)
    }
    let name = "AutospeakUpgradeTests." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
    defaults.set(bytes, forKey: ConfigStore.key)
    let saved = ConfigStore.load(defaults)
    XCTAssertFalse(saved.corruptedSavedData)
    XCTAssertFalse(saved.setup.needsSetup)
    XCTAssertFalse(saved.setup.skipWelcome)
    XCTAssertEqual(saved.config.provider, .claude)
    XCTAssertEqual(saved.config.providerModel, "sonnet")
    XCTAssertFalse(saved.config.conversation.prepareRecentReplies)
    return (saved.config, defaults, bytes)
  }

  func testSaved071ProfileKeepsRoutingAndShortcutsThroughPermissionRecovery() async throws {
    let (settings, defaults, bytes) = try load071Profile()
    XCTAssertFalse(settings.isEnabled)
    XCTAssertEqual(settings.enabledApps, [.messages])
    XCTAssertEqual(settings.debounceSeconds, 0.75)
    XCTAssertTrue(settings.usesLocalModel && settings.refreshesOnDevice && settings.temporaryLocalReplies)
    XCTAssertEqual(settings.conversation.historyMinutes, 37)
    XCTAssertFalse(settings.conversation.automaticSuggestions)
    XCTAssertTrue(settings.conversation.continueWhileTyping)
    XCTAssertFalse(settings.attachScreenshotForDetails)

    let local = RecoveryServices(), cli = RecoveryServices()
    let coordinator = AutospeakCoordinator(config: settings, backend: cli, localBackend: local,
                                           capturer: local, inserter: local)
    let recovery = MenuPermissionRecovery()
    func check(_ access: SystemAccess) -> Bool {
      recovery.apply(access, coordinator: coordinator, guide: nil, session: nil,
                     startTracking: {}, stopTracking: {}, record: { _, _ in })
    }
    XCTAssertFalse(check(missing))
    XCTAssertFalse(check(ready))
    XCTAssertEqual(coordinator.config, settings)
    XCTAssertEqual(local.captures, 0)
    var enabled = settings
    enabled.isEnabled = true
    coordinator.config = enabled
    XCTAssertTrue(check(ready))
    await coordinator.handleFocusUpdate(snapshot())
    await coordinator.pollCaptureIfNeeded()
    XCTAssertEqual(local.requests + cli.requests, 0)
    await coordinator.handleKeyEvent(.keyR(modifiers: .option))
    let token = try XCTUnwrap(coordinator.activeDisplayedToken)
    XCTAssertEqual(local.requests, 1)
    XCTAssertEqual(cli.requests, 0)
    XCTAssertFalse(check(missing))
    XCTAssertTrue(check(ready))
    await coordinator.handleFocusUpdate(snapshot())
    let stale = await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
    XCTAssertEqual(stale, .passThrough)
    await coordinator.handleKeyEvent(.keyR(modifiers: .option))
    XCTAssertNotNil(coordinator.activeDisplayedToken)
    await coordinator.handleKeyEvent(.escape)
    XCTAssertNil(coordinator.activeDisplayedToken)
    await coordinator.handleKeyEvent(.keyD(modifiers: .option))
    XCTAssertTrue(coordinator.isDetailsOpen)
    XCTAssertEqual(cli.requests, 1)
    XCTAssertEqual(coordinator.config, enabled)
    XCTAssertEqual(defaults.data(forKey: ConfigStore.key), bytes)
  }

  func testEnabled071CLIProfileKeepsAutomaticRepliesAndRefreshThroughPermissionRepair() async throws {
    let (settings, defaults, bytes) = try load071Profile(automaticCLI: true)
    XCTAssertTrue(settings.isEnabled)
    XCTAssertTrue(settings.conversation.automaticSuggestions)
    XCTAssertFalse(settings.usesLocalModel)
    XCTAssertFalse(settings.refreshWithCodex)
    XCTAssertFalse(settings.refreshesOnDevice)
    XCTAssertTrue(settings.temporaryLocalReplies)

    @MainActor final class Clock {
      var now = Date(timeIntervalSinceReferenceDate: 1_000)
    }
    let clock = Clock()
    let cli = RecoveryServices()
    let coordinator = AutospeakCoordinator(config: settings, backend: cli, localBackend: nil,
      capturer: cli, inserter: cli, clock: { MainActor.assumeIsolated { clock.now } })
    let session = SettingsSession(config: settings, page: .setup, access: ready, local: .missing, models: [],
      requestAccessibility: { XCTFail("Repair must not request new permission consent") },
      requestRecording: { XCTFail("Repair must not request new permission consent") })
    var finished: AutospeakConfig?
    let guide = SetupGuide(config: settings, session: session, purpose: .repair, appURL: nil,
      resolve: { _, _ in XCTFail("Repair must not choose another provider"); return nil },
      openURL: { _ in XCTFail("Repair must not open settings automatically"); return false },
      onRequest: { _ in XCTFail("Repair must not request new permission consent") },
      onStart: { XCTFail("Returning users must bypass first-run consent") },
      onFinish: { finished = $0; coordinator.config = $0 })
    let recovery = MenuPermissionRecovery()
    func check(_ access: SystemAccess) -> Bool {
      recovery.apply(access, coordinator: coordinator, guide: guide, session: session,
                     startTracking: {}, stopTracking: {}, record: { _, _ in })
    }
    func assertRouting(startingAt requests: Int) async {
      await coordinator.handleFocusUpdate(snapshot())
      await coordinator.pollCaptureIfNeeded()
      clock.now = clock.now.addingTimeInterval(3)
      await coordinator.pollCaptureIfNeeded()
      XCTAssertEqual(cli.requests, requests + 1)
      XCTAssertNotNil(coordinator.activeDisplayedToken)
      await coordinator.handleKeyEvent(.keyR(modifiers: .option))
      XCTAssertEqual(cli.requests, requests + 2)
      XCTAssertNotNil(coordinator.activeDisplayedToken)
      XCTAssertFalse(coordinator.showingTemporaryReply)
      XCTAssertFalse(coordinator.showingLocalFallback)
      XCTAssertNil(coordinator.lastErrorMessage)
      XCTAssertEqual(coordinator.config, settings)
      XCTAssertEqual(defaults.data(forKey: ConfigStore.key), bytes)
    }

    XCTAssertTrue(check(ready))
    await assertRouting(startingAt: 0)
    XCTAssertFalse(check(missing))
    XCTAssertEqual(guide.stage, .screen)
    XCTAssertNil(coordinator.activeDisplayedToken)
    XCTAssertTrue(check(ready))
    XCTAssertEqual(guide.stage, .apps)
    XCTAssertTrue(guide.canContinue)
    guide.advance()
    XCTAssertEqual(finished, settings)
    XCTAssertTrue(guide.requested.isEmpty)
    XCTAssertEqual(session.local, .missing)
    XCTAssertNil(session.downloadTask)
    XCTAssertNil(session.loginTask)
    await assertRouting(startingAt: 2)
  }

  func testRevocationCancelsPendingReplyAndRestorationRejectsItsLateCompletion() async throws {
    for revoked in [SystemAccess(accessibility: false, recording: true),
                    SystemAccess(accessibility: true, recording: false), missing] {
      let flow = RecoveryFlow(enabled: true)
      defer { flow.onStart = nil; flow.onStop = nil; flow.onGranted = nil }
      XCTAssertNil(flow.recovery.access)
      XCTAssertTrue(flow.read(ready))
      XCTAssertEqual(flow.events, ["start"] + grantedDiagnostics)
      XCTAssertNil(flow.schedule.deadline)
      await flow.coordinator.handleFocusUpdate(snapshot())
      let started = XCTestExpectation(description: "Offline suggestion request started")
      flow.services.onRequest = { started.fulfill() }
      let request = Task { await flow.coordinator.handleKeyEvent(.keyR(modifiers: .option)) }
      defer {
        request.cancel()
        flow.services.onRequest = nil
        flow.services.pending?.resume(returning: .init(suggestions: []))
        flow.services.pending = nil
      }
      guard await XCTWaiter.fulfillment(of: [started], timeout: 2) == .completed else {
        XCTFail("The offline suggestion request did not start")
        return
      }
      let completion = try XCTUnwrap(flow.services.pending)
      XCTAssertTrue(flow.coordinator.isGenerating)
      let epoch = flow.coordinator.memoryClearEpoch
      flow.events.removeAll()
      flow.onStop = {
        XCTAssertFalse(flow.recovery.tracking)
        XCTAssertEqual(flow.recovery.access, self.ready)
        XCTAssertEqual(flow.session.access, self.ready)
        XCTAssertTrue(flow.coordinator.isGenerating)
        flow.reschedule()
      }

      XCTAssertFalse(flow.read(revoked))
      XCTAssertEqual(flow.events, ["stop",
        revoked.accessibility ? "DeviceControl: Device Control granted" :
          "DeviceControl: Enable Device Control (Accessibility) in System Settings.",
        revoked.recording ? "ScreenRecording: Screen Recording granted" :
          "ScreenRecording: Enable Screen & System Audio Recording in System Settings."])
      XCTAssertEqual(flow.session.access, revoked)
      XCTAssertEqual(flow.guide?.stage, revoked.recording ? .accessibility : .screen)
      XCTAssertEqual(flow.coordinator.status,
        .permissionsRequired(accessibility: revoked.accessibility, screenRecording: revoked.recording))
      XCTAssertEqual(flow.coordinator.memoryClearEpoch, epoch + 1)
      XCTAssertNil(flow.coordinator.activeSnapshot)
      XCTAssertNil(flow.coordinator.currentBundle)
      XCTAssertFalse(flow.coordinator.isBusy)
      XCTAssertTrue(flow.coordinator.currentDisplayedTokens.isEmpty)
      XCTAssertEqual(flow.schedule.deadline, flow.now.addingTimeInterval(0.6))
      let events = flow.events
      XCTAssertFalse(flow.read(revoked))
      XCTAssertEqual(flow.events, events)
      XCTAssertEqual(flow.coordinator.memoryClearEpoch, epoch + 1)

      flow.onStart = {
        XCTAssertTrue(flow.recovery.tracking)
        XCTAssertEqual(flow.recovery.access, revoked)
        XCTAssertEqual(flow.session.access, revoked)
        flow.reschedule()
      }
      flow.onGranted = {
        XCTAssertEqual(flow.recovery.access, self.ready)
        XCTAssertEqual(flow.session.access, self.ready)
        XCTAssertEqual(flow.coordinator.status,
          .permissionsRequired(accessibility: revoked.accessibility, screenRecording: revoked.recording))
        flow.reschedule()
      }
      flow.events.removeAll()
      XCTAssertTrue(flow.read(ready))
      XCTAssertEqual(flow.events, ["start", "granted"] + grantedDiagnostics)
      XCTAssertEqual(flow.guide?.stage, .apps)
      XCTAssertEqual(flow.coordinator.status, .idle)
      XCTAssertNil(flow.schedule.deadline)
      XCTAssertNil(flow.coordinator.activeSnapshot)

      let fresh = snapshot()
      await flow.coordinator.handleFocusUpdate(fresh)
      let generation = flow.coordinator.currentGenerationID
      flow.services.onRequest = nil
      flow.services.pending = nil
      completion.resume(returning: .init(suggestions: [.init(text: "stale reply", tone: "")]))
      _ = await request.value
      XCTAssertEqual(flow.coordinator.activeSnapshot, fresh)
      XCTAssertEqual(flow.coordinator.currentGenerationID, generation)
      XCTAssertNil(flow.coordinator.currentBundle)
      XCTAssertNil(flow.coordinator.activeGhostText)
      XCTAssertTrue(flow.coordinator.currentDisplayedTokens.isEmpty)
      XCTAssertFalse(flow.coordinator.isBusy)
      XCTAssertEqual(flow.services.requests, 1)

      await flow.coordinator.handleKeyEvent(.keyR(modifiers: .option))
      XCTAssertEqual(flow.services.requests, 2)
      XCTAssertEqual(flow.coordinator.activeGhostText, "Tuesday works for me")
      XCTAssertEqual(flow.coordinator.activeDisplayedToken?.focusToken, fresh.focusToken)
      XCTAssertTrue(flow.coordinator.config.isEnabled)
    }
  }

  func testPausedSetupAndSettingsStopPollingWhenHiddenOrMinimizedAndRecoverOnReactivation() {
    for setup in [true, false] {
      for inactive in [(isVisible: false, isMiniaturized: false), (isVisible: true, isMiniaturized: true)] {
        let flow = RecoveryFlow(enabled: false, setup: setup)
        flow.windows = [(true, false)]
        XCTAssertFalse(flow.read(missing))
        XCTAssertEqual(flow.session.access, missing)
        if setup { XCTAssertEqual(flow.guide?.stage, .screen) }
        let interval = setup ? 0.6 : 1.5
        XCTAssertEqual(flow.schedule.deadline, flow.now.addingTimeInterval(interval))
        let events = flow.events
        let epoch = flow.coordinator.memoryClearEpoch
        flow.read(missing)
        XCTAssertEqual(flow.events, events)
        XCTAssertEqual(flow.coordinator.memoryClearEpoch, epoch)

        flow.windows = [inactive]
        flow.reschedule()
        XCTAssertNil(flow.schedule.deadline)
        XCTAssertNil(flow.schedule.fireDelay(now: flow.now))
        flow.now = flow.now.addingTimeInterval(10)
        flow.windows = [(true, false)]
        let screenGranted = SystemAccess(accessibility: false, recording: true)
        XCTAssertFalse(flow.read(screenGranted))
        XCTAssertEqual(flow.session.access, screenGranted)
        if setup { XCTAssertEqual(flow.guide?.stage, .accessibility) }
        XCTAssertEqual(flow.schedule.deadline, flow.now.addingTimeInterval(interval))
        XCTAssertEqual(flow.coordinator.status, .permissionsRequired(accessibility: false, screenRecording: true))

        XCTAssertFalse(flow.read(ready))
        XCTAssertEqual(flow.session.access, ready)
        if setup { XCTAssertEqual(flow.guide?.stage, .apps) }
        XCTAssertEqual(flow.coordinator.status, .paused)
        XCTAssertFalse(flow.recovery.tracking)
        XCTAssertNil(flow.schedule.deadline)
        XCTAssertFalse(flow.coordinator.config.isEnabled)
        XCTAssertEqual(flow.services.requests, 0)
        XCTAssertEqual(flow.services.captures, 0)
        XCTAssertNil(flow.session.loginTask)
        XCTAssertNil(flow.session.downloadTask)
        XCTAssertEqual(Array(flow.events.suffix(2)), grantedDiagnostics)
      }
    }
  }

  func testRecheckCorrectsAnInterveningSettingsReadingWithoutRepeatingDiagnostics() throws {
    for partial in [SystemAccess(accessibility: false, recording: true),
                    SystemAccess(accessibility: true, recording: false)] {
      for current in [ready, partial] {
        for setup in [true, false] {
          let flow = RecoveryFlow(enabled: false, setup: false)
          flow.read(current)
          flow.events.removeAll()
          // Opening Settings takes a separate reading between menu polls.
          flow.session.access = current.ready ? partial : ready
          if setup {
            flow.attachGuide { [weak flow] in flow?.read(current) }
            let guide = try XCTUnwrap(flow.guide)
            guide.recheck()
            XCTAssertEqual(guide.stage.permission, current.missing)
            XCTAssertFalse(guide.needsRestart)
          } else {
            flow.read(current)
          }
          XCTAssertEqual(flow.session.access, current)
          XCTAssertEqual(flow.events, setup && current.ready ? ["granted"] : [])
          XCTAssertFalse(flow.recovery.tracking)
        }
      }
    }
  }

  func testFirstRunRecheckPreservesWelcomeAndRestoresThePendingStep() {
    for stage in [SetupGuide.Stage.welcome, .model, .apps] {
      let flow = RecoveryFlow(enabled: false, setup: false)
      var current = ready
      let guide = SetupGuide(config: flow.coordinator.config, session: flow.session,
        purpose: .firstRun, skipWelcome: stage != .welcome, appURL: nil,
        resolve: { _, _ in nil }, onRecheck: { [weak flow] in flow?.read(current) })
      flow.guide = guide
      if stage == .apps { guide.advance() }
      XCTAssertEqual(guide.stage, stage)
      current = missing
      flow.read(current)
      XCTAssertEqual(guide.stage, stage == .welcome ? .welcome : .screen)
      current = ready
      flow.read(current)
      // Simulate reopening after an inconsistent read from macOS.
      flow.session.access = missing
      guide.updateAccess(missing)
      guide.recheck()
      XCTAssertEqual(flow.session.access, ready)
      XCTAssertEqual(guide.stage, stage)
      XCTAssertFalse(guide.needsRestart)
      XCTAssertFalse(flow.recovery.tracking)
      XCTAssertEqual(flow.services.requests, 0)
    }
  }

  func testSynchronousCallbacksCanRecheckAccessAndUseTheCurrentSetupState() {
    let flow = RecoveryFlow(enabled: true, setup: false)
    defer { flow.onStart = nil; flow.onGranted = nil }
    flow.session.access = missing
    flow.onStart = {
      XCTAssertTrue(flow.recovery.tracking)
      flow.attachGuide()
      XCTAssertEqual(flow.guide?.stage, .screen)
      flow.reschedule()
    }
    flow.onGranted = {
      XCTAssertEqual(flow.recovery.access, self.ready)
      XCTAssertEqual(flow.session.access, self.ready)
      XCTAssertTrue(flow.read(self.ready))
    }
    XCTAssertTrue(flow.read(ready))
    XCTAssertEqual(flow.guide?.stage, .apps)
    XCTAssertEqual(flow.events, ["start", "granted"] + grantedDiagnostics)
    XCTAssertEqual(flow.coordinator.status, .idle)
    XCTAssertNil(flow.schedule.deadline)
    XCTAssertEqual(flow.services.requests, 0)
    XCTAssertEqual(flow.services.captures, 0)
  }

  func testNewReadingDuringTrackingOrSetupWinsOverAStaleGrant() {
    for duringStart in [false, true] {
      let flow = RecoveryFlow(enabled: true)
      defer { flow.onStart = nil; flow.onGranted = nil }
      XCTAssertFalse(flow.read(missing))
      flow.events.removeAll()
      let recheck = { XCTAssertFalse(flow.read(self.missing)) }
      if duringStart { flow.onStart = recheck } else { flow.onGranted = recheck }
      XCTAssertFalse(flow.read(ready))
      XCTAssertFalse(flow.recovery.tracking)
      XCTAssertEqual(flow.recovery.access, missing)
      XCTAssertEqual(flow.session.access, missing)
      XCTAssertEqual(flow.guide?.stage, .screen)
      XCTAssertEqual(flow.coordinator.status, .permissionsRequired(accessibility: false, screenRecording: false))
      XCTAssertEqual(flow.schedule.deadline, flow.now.addingTimeInterval(0.6))
      XCTAssertFalse(flow.events.contains(where: grantedDiagnostics.contains))
    }
  }

  func testRecoveryPollingOnlyInspectsWindowsWhenPausedAndMissingAccess() {
    let flow = RecoveryFlow(enabled: false, setup: false)
    func unexpectedWindows() -> [(isVisible: Bool, isMiniaturized: Bool)] {
      XCTFail("This access state does not need window inspection")
      return []
    }
    XCTAssertFalse(flow.recovery.needsPolling(enabled: false, windows: unexpectedWindows()))
    flow.read(missing)
    XCTAssertTrue(flow.recovery.needsPolling(enabled: true, windows: unexpectedWindows()))
    flow.read(ready)
    XCTAssertFalse(flow.recovery.needsPolling(enabled: false, windows: unexpectedWindows()))
    XCTAssertFalse(flow.recovery.needsPolling(enabled: true, windows: unexpectedWindows()))
  }
}
