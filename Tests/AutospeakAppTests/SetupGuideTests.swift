import AppKit
import AutospeakCore
import os
import XCTest
@testable import AutospeakApp

@MainActor final class SetupGuideTests: XCTestCase {
  private let ready = SystemAccess(accessibility: true, recording: true)
  private func makeSession(_ access: SystemAccess, local: LocalAvailability = .ready) -> SettingsSession {
    SettingsSession(config: .init(isEnabled: false), page: .setup, access: access, local: local, models: [])
  }

  func testFreshAndResetInstallsStayInSetupButExistingProfilesAndSimulationsDoNot() {
    for saved in [true, false] {
      for reset in [true, false] {
        for started in [true, false] {
          for mock in [true, false] {
            let launch = SetupLaunch(saved: saved, corrupted: reset, started: started, simulated: mock)
            XCTAssertEqual(launch.needsSetup, (!saved || reset) && !mock)
            XCTAssertEqual(launch.skipWelcome, launch.needsSetup && started)
          }
        }
      }
    }
  }

  func testUnrecognizedSettingsNeverStartWithAnEnabledProvider() throws {
    let name = "setup-test-" + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let fresh = ConfigStore.load(defaults)
    XCTAssertFalse(fresh.corruptedSavedData)
    XCTAssertFalse(fresh.config.isEnabled)
    XCTAssertTrue(fresh.setup.needsSetup)
    XCTAssertFalse(fresh.setup.skipWelcome)
    XCTAssertFalse(ConfigStore.load(defaults, simulated: true).setup.needsSetup)
    defaults.set(true, forKey: SetupLaunch.startedKey)
    XCTAssertTrue(ConfigStore.load(defaults).setup.skipWelcome)
    for invalid in ["not a profile", Data([0, 1]), 123] as [Any] {
      defaults.set(invalid, forKey: ConfigStore.key)
      let loaded = ConfigStore.load(defaults)
      XCTAssertTrue(loaded.corruptedSavedData)
      XCTAssertTrue(loaded.setup.needsSetup)
      XCTAssertFalse(loaded.config.isEnabled)
      XCTAssertFalse(loaded.config.attachScreenshotForDetails)
    }
    var profile = AutospeakConfig()
    profile.temporaryLocalReplies = true
    profile.inlineSpeed = .fast
    defaults.set(try JSONEncoder().encode(profile), forKey: ConfigStore.key)
    let returning = ConfigStore.load(defaults)
    XCTAssertEqual(returning.config, profile)
    XCTAssertFalse(returning.setup.needsSetup)
    XCTAssertFalse(returning.setup.skipWelcome)
  }

  func testPermissionRepairHasADistinctWindowTitle() {
    _ = NSApplication.shared
    let denied = SystemAccess(accessibility: false, recording: false)
    for purpose in [SetupGuide.Purpose.firstRun, .edit, .repair] {
      let guide = SetupGuide(config: .init(), session: makeSession(denied), purpose: purpose, appURL: nil)
      let window = SetupWindow.make(guide)
      defer { window.close() }
      XCTAssertEqual(window.title, purpose == .repair ? "Restore Autospeak Access" : "Set Up Autospeak")
    }
  }

  func testWindowReturnAdvancesOneStepAtATimeAndNeverAutoEnables() async throws {
    _ = NSApplication.shared
    var requests = [String]()
    var finished = [AutospeakConfig]()
    let config = AutospeakConfig(isEnabled: false)
    let state = SettingsSession(config: config, page: .setup, access: .init(accessibility: false, recording: false),
      local: .ready, models: [], requestAccessibility: { requests.append("access") },
      requestRecording: { requests.append("screen") })
    let guide = SetupGuide(config: config, session: state, purpose: .firstRun, resolve: { _, _ in nil },
                           openURL: { _ in XCTFail("Unexpected settings link"); return false },
                           onFinish: { finished.append($0) })
    let window = SetupWindow.make(guide)
    defer { window.close() }
    window.setFrameOrigin(CGPoint(x: (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 3000, y: 0))
    XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
    window.orderFrontRegardless()
    func pressReturn(to stage: SetupGuide.Stage, repeatKey: Bool = false) async throws {
      let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 10, windowNumber: window.windowNumber, context: nil, characters: "\r",
        charactersIgnoringModifiers: "\r", isARepeat: repeatKey, keyCode: 36))
      try await Task.sleep(for: .milliseconds(70))
      window.displayIfNeeded()
      if repeatKey { window.sendEvent(event) }
      else { XCTAssertTrue(window.performKeyEquivalent(with: event)) }
      try await Task.sleep(for: .milliseconds(160))
      XCTAssertEqual(guide.stage, stage)
      XCTAssertFalse(window.isKeyWindow)
    }
    try await pressReturn(to: .screen)
    try await pressReturn(to: .screen, repeatKey: true)
    XCTAssertTrue(requests.isEmpty)
    try await pressReturn(to: .screen)
    XCTAssertEqual(requests, ["screen"])
    guide.updateAccess(.init(accessibility: false, recording: true))
    try await pressReturn(to: .accessibility)
    XCTAssertEqual(requests, ["screen", "access"])
    guide.updateAccess(ready)
    try await pressReturn(to: .apps)
    XCTAssertTrue(finished.isEmpty)
    try await pressReturn(to: .apps, repeatKey: true)
    XCTAssertTrue(finished.isEmpty)
    try await pressReturn(to: .apps)
    XCTAssertEqual(finished.count, 1)
    XCTAssertEqual(finished.first?.isEnabled, true)
    XCTAssertEqual(finished.first?.refreshesOnDevice, true)
    XCTAssertNil(state.downloadTask)
    XCTAssertNil(state.loginTask)
  }

  func testGrantOrderResumptionAndRevocation() {
    for ax in [true, false] {
      for screen in [true, false] {
        let access = SystemAccess(accessibility: ax, recording: screen)
        let step: SetupGuide.Stage = !screen ? .screen : (!ax ? .accessibility : .model)
        var saved = [AutospeakConfig]()
        var starts = 0
        let setup = SetupGuide(config: .init(isEnabled: false), session: makeSession(access), purpose: .firstRun,
                               onStart: { starts += 1 }, onFinish: { saved.append($0) })
        XCTAssertEqual(setup.stage, .welcome)
        setup.advance()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(setup.stage, step)
        let resumed = SetupGuide(config: setup.original, session: makeSession(access), purpose: .firstRun, skipWelcome: true)
        XCTAssertEqual(resumed.stage, step)
        setup.updateAccess(.init(accessibility: false, recording: true))
        XCTAssertEqual(setup.stage, .accessibility)
        setup.updateAccess(ready)
        XCTAssertEqual(setup.stage, .model)
        setup.advance()
        XCTAssertEqual(setup.stage, .apps)
        setup.apps.removeAll()
        setup.advance()
        XCTAssertTrue(saved.isEmpty)
        setup.apps = [.discord]
        setup.automatic = false
        setup.updateAccess(.init(accessibility: false, recording: false))
        XCTAssertEqual(setup.stage, .screen)
        setup.updateAccess(ready)
        XCTAssertEqual(setup.stage, .apps)
        XCTAssertTrue(saved.isEmpty)
        setup.advance()
        setup.advance()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.isEnabled, true)
        XCTAssertEqual(saved.first?.enabledApps, [.discord])
        XCTAssertEqual(saved.first?.conversation.automaticSuggestions, false)
        XCTAssertEqual(saved.first?.refreshesOnDevice, true)
        XCTAssertEqual(saved.first?.conversation.prepareRecentReplies, false)
        XCTAssertFalse(setup.original.isEnabled)
      }
    }
  }

  func testNoPermissionRequestsUntilUserAsksAndNoRepeatedPrompts() {
    var requests = [String]()
    var links = [URL]()
    var check = false
    let config = AutospeakConfig(isEnabled: false)
    let session = SettingsSession(config: config, page: .setup, access: .init(accessibility: false, recording: false),
                                  local: .ready, models: [], requestAccessibility: { requests.append("access") },
                                  requestRecording: { requests.append("screen") })
    let setup = SetupGuide(config: config, session: session, purpose: .firstRun, appURL: URL(filePath: "/tmp/file"),
                           openURL: { links.append($0); return false }, onRecheck: { check = true })
    XCTAssertNil(setup.appURL)
    setup.advance()
    setup.back()
    setup.advance()
    XCTAssertTrue(requests.isEmpty)
    XCTAssertFalse(check)
    setup.advance()
    XCTAssertEqual(requests, ["screen"])
    setup.advance()
    XCTAssertEqual(links, [MacPermission.screen.settingsURL])
    XCTAssertTrue(setup.openFailed)
    setup.recheck()
    XCTAssertTrue(check && setup.needsRestart)
    setup.updateAccess(.init(accessibility: false, recording: true))
    XCTAssertFalse(setup.openFailed || setup.needsRestart)
    setup.advance()
    setup.advance()
    XCTAssertEqual(links.last, MacPermission.accessibility.settingsURL)
    XCTAssertEqual(requests, ["screen", "access"])
    setup.updateAccess(ready)
    XCTAssertEqual(setup.stage, .model)
    XCTAssertNil(session.loginTask)
    XCTAssertNil(session.downloadTask)
  }

  func testResumedSetupOpensSettingsWhenMacOSWillNotPromptAgain() {
    var requests = [MacPermission]()
    var links = [URL]()
    var grants = 0
    let session = SettingsSession(config: .init(isEnabled: false), page: .setup,
      access: .init(accessibility: false, recording: false), local: .ready, models: [])
    let setup = SetupGuide(config: .init(isEnabled: false), session: session, purpose: .firstRun, skipWelcome: true,
                           asked: [.screen], openURL: { links.append($0); return true },
                           onRequest: { requests.append($0) }, onGranted: { grants += 1 })
    XCTAssertTrue(setup.opensSettings(for: .screen))
    XCTAssertFalse(setup.opensSettings(for: .accessibility))
    setup.advance()
    XCTAssertEqual(requests, [.screen])
    XCTAssertEqual(links, [MacPermission.screen.settingsURL])
    setup.updateAccess(.init(accessibility: false, recording: true))
    XCTAssertEqual(grants, 1)
    setup.advance()
    XCTAssertEqual(requests, [.screen, .accessibility])
    XCTAssertEqual(links.count, 1)
    setup.updateAccess(ready)
    setup.updateAccess(ready)
    XCTAssertEqual(grants, 2)
    // Revoked access returns to its step without raising the window.
    setup.updateAccess(.init(accessibility: true, recording: false))
    XCTAssertEqual(setup.stage, .screen)
    XCTAssertEqual(grants, 2)
  }

  func testReturningFromSettingsUsesFreshGrantsWithoutRequestingTheNextPermission() {
    for purpose in [SetupGuide.Purpose.firstRun, .repair] {
      for screenFirst in [true, false] {
        let config = AutospeakConfig(isEnabled: false, enabledApps: [.discord])
        let session = makeSession(.init(accessibility: false, recording: false))
        var checked = SystemAccess(accessibility: !screenFirst, recording: screenFirst)
        var requests = [MacPermission]()
        var finished = [AutospeakConfig]()
        func openGuide() -> SetupGuide {
          SetupGuide(config: config, session: session, purpose: purpose, skipWelcome: true,
            asked: [.screen], openURL: { _ in XCTFail("Already granted"); return false },
            onRequest: { requests.append($0) }, onRecheck: { session.access = checked },
            onFinish: { finished.append($0) })
        }
        let guide = openGuide()
        guide.recheck()
        XCTAssertEqual(guide.stage, screenFirst ? .accessibility : .screen)
        XCTAssertEqual(guide.needsRestart, !screenFirst)
        let resumed = openGuide()
        XCTAssertEqual(resumed.stage, guide.stage)
        XCTAssertFalse(resumed.needsRestart)
        checked = ready
        resumed.advance()
        XCTAssertEqual(resumed.stage, purpose == .repair ? .apps : .model)
        XCTAssertTrue(requests.isEmpty && finished.isEmpty)
        XCTAssertFalse(resumed.original.isEnabled)
        if purpose == .repair {
          resumed.advance()
          XCTAssertEqual(finished, [config])
        }
      }
    }
  }

  func testSettingsLinkResultAndDragGuideStayOnTheRequestingStep() {
    for opened in [true, false] {
      let session = makeSession(.init(accessibility: false, recording: false))
      let guide = SetupGuide(config: .init(isEnabled: false), session: session, purpose: .repair,
        asked: [.screen], appURL: URL(filePath: "/test/Autospeak.app"), openURL: { url in
          XCTAssertEqual(url, MacPermission.screen.settingsURL)
          session.access.recording = true
          return opened
        }, onShowDragGuide: { _, _ in XCTFail("Screen access already granted") })
      guide.advance()
      XCTAssertEqual(guide.stage, .accessibility)
      XCTAssertEqual(guide.requested, [.screen])
      XCTAssertFalse(guide.openFailed || guide.needsRestart)
      XCTAssertTrue(guide.canContinue)
    }
  }

  func testGrantAtRecoveryTimeCancelsResetOrManualReopen() {
    for reset in [true, false] {
      let session = makeSession(.init(accessibility: false, recording: false))
      var granted = false
      let guide = SetupGuide(config: .init(isEnabled: false), session: session, purpose: .repair,
        asked: [.screen], appURL: URL(filePath: "/test/Autospeak.app"),
        relaunch: { _ in XCTFail("Unnecessary relaunch"); return false },
        resetPermission: { _ in XCTFail("Unnecessary reset"); return false },
        onRecheck: { session.access.recording = granted })
      guide.recheck()
      XCTAssertTrue(guide.canReset)
      granted = true
      XCTAssertEqual(guide.permissionAction, .restart)
      if reset { guide.resetAndRestart(.screen) } else { guide.advance() }
      XCTAssertEqual(guide.stage, .accessibility)
      XCTAssertEqual(guide.permissionAction, .request(.accessibility))
      XCTAssertFalse(guide.recovering || guide.needsRestart || guide.canReset)
      XCTAssertTrue(guide.canContinue)
      XCTAssertTrue(guide.requested.isEmpty)
    }
  }

  func testRecoveryPrimaryRechecksAccessAndRestoresTheCorrectStepForEachPurpose() {
    for purpose in [SetupGuide.Purpose.firstRun, .edit, .repair] {
      let session = makeSession(.init(accessibility: true, recording: false))
      var grant = false
      var starts = 0
      let guide = SetupGuide(config: .init(isEnabled: false), session: session, purpose: purpose,
        asked: [.screen], appURL: URL(filePath: "/test/Autospeak.app"),
        openURL: { _ in XCTFail("Already granted"); return false },
        relaunch: { _ in XCTFail("Already granted"); return false },
        onStart: { starts += 1 }, onRecheck: { session.access.recording = grant },
        onFinish: { _ in XCTFail("Unexpected save") })
      if purpose != .repair { guide.advance() }
      XCTAssertEqual(starts, purpose == .firstRun ? 1 : 0)
      XCTAssertEqual(guide.permissionAction, .settings)
      guide.recheck()
      XCTAssertEqual(guide.permissionAction, .restart)
      grant = true
      guide.advance()
      XCTAssertEqual(guide.stage, purpose == .repair ? .apps : .model)
      XCTAssertNil(guide.permissionAction)
      XCTAssertFalse(guide.recovering || guide.needsRestart)
      XCTAssertTrue(guide.requested.isEmpty)
    }
  }

  func testReopenRunsOnceOnRequestAndRecovers() async throws {
    let app = URL(filePath: "/Users/test/Tools/Autospeak.app", directoryHint: .isDirectory)
    var opened = [URL]()
    var pending: CheckedContinuation<Bool, Never>?
    let access = SystemAccess(accessibility: true, recording: false)
    let setup = SetupGuide(config: .init(isEnabled: false), session: makeSession(access), purpose: .firstRun,
                           skipWelcome: true, appURL: app, openURL: { _ in false }, relaunch: { url in
      opened.append(url)
      return await withCheckedContinuation { pending = $0 }
    })
    XCTAssertTrue(setup.canRestart)
    setup.restart()
    XCTAssertFalse(setup.restarting)
    setup.advance()
    setup.recheck()
    XCTAssertEqual(setup.permissionAction, .restart)
    setup.advance()
    setup.advance()
    for _ in 0..<100 where pending == nil { await Task.yield() }
    XCTAssertEqual(opened, [app])
    XCTAssertTrue(setup.restarting)
    try XCTUnwrap(pending).resume(returning: false)
    for _ in 0..<100 where setup.restarting { await Task.yield() }
    XCTAssertTrue(setup.restartFailed)
    XCTAssertFalse(setup.restarting)
    XCTAssertEqual(setup.permissionAction, .settings)
    setup.advance()
    XCTAssertTrue(setup.openFailed)
    XCTAssertEqual(setup.permissionAction, .settings)
    XCTAssertFalse(setup.restartFailed)
    XCTAssertTrue(setup.canContinue)
    setup.updateAccess(ready)
    XCTAssertFalse(setup.openFailed || setup.restartFailed || setup.needsRestart)
    let source = SetupGuide(config: .init(isEnabled: false), session: makeSession(access), purpose: .firstRun,
                            appURL: URL(filePath: "/tmp/debug"), relaunch: { _ in true })
    XCTAssertFalse(source.canRestart)
  }

  func testReopenedSetupJoinsRelaunchAndCanRetryAfterFailure() async throws {
    let app = URL(filePath: "/Users/test/Tools/Autospeak.app", directoryHint: .isDirectory)
    let launch = SetupRelaunch()
    var requested = 0
    var opened = [URL]()
    var pending: CheckedContinuation<Bool, Never>?
    func openSetup() -> SetupGuide {
      let access = SystemAccess(accessibility: true, recording: false)
      let setup = SetupGuide(config: .init(isEnabled: false), session: makeSession(access), purpose: .firstRun,
                             skipWelcome: true, appURL: app, openURL: { _ in true }, relaunch: { url in
        requested += 1
        return await launch.run {
          opened.append(url)
          if opened.count > 1 { return true }
          return await withCheckedContinuation { pending = $0 }
        }
      })
      setup.advance()
      setup.recheck()
      setup.restart()
      return setup
    }
    let first = openSetup()
    for _ in 0..<100 where pending == nil { await Task.yield() }
    let second = openSetup()
    for _ in 0..<100 where requested != 2 { await Task.yield() }
    XCTAssertEqual(requested, 2)
    XCTAssertEqual(opened, [app])
    try XCTUnwrap(pending).resume(returning: false)
    for _ in 0..<100 where first.restarting || second.restarting { await Task.yield() }
    XCTAssertTrue(first.restartFailed && second.restartFailed)
    second.restart()
    for _ in 0..<100 where second.restarting { await Task.yield() }
    XCTAssertFalse(second.restartFailed || second.restarting)
    let third = openSetup()
    for _ in 0..<100 where third.restarting { await Task.yield() }
    XCTAssertFalse(third.restartFailed || third.restarting)
    XCTAssertEqual(opened, [app, app])
  }

  func testRepairAndVoluntarySetupRespectExistingProfile() async {
    var config = AutospeakConfig(isEnabled: false, enabledApps: [.instagram, .genericBrowserChat])
    config.provider = .claude
    config.providerModel = "opus"
    config.temporaryLocalReplies = true
    config.fullLocalHistory = true
    config.conversation.continueWhileTyping = true
    config.conversation.prepareRecentReplies = false
    config.conversation.discordDisplayNames = ["dev"]
    var completed: AutospeakConfig?
    let repair = SetupGuide(config: config, session: makeSession(.init(accessibility: true, recording: false)),
                            purpose: .repair, onFinish: { completed = $0 })
    XCTAssertEqual(repair.stage, .screen)
    repair.updateAccess(ready)
    XCTAssertEqual(repair.stage, .apps)
    repair.advance()
    XCTAssertEqual(completed, config)
    let edit = SetupGuide(config: config, session: makeSession(ready), purpose: .edit,
                          resolve: { provider, _ in provider == .claude ? URL(filePath: "/test/claude") : nil })
    XCTAssertFalse(edit.local)
    edit.advance()
    await edit.detectProviders()
    XCTAssertTrue(edit.canContinue)
    XCTAssertEqual(edit.proposal, config)
    edit.local = true
    XCTAssertTrue(edit.proposal.refreshesOnDevice)
    XCTAssertTrue(edit.proposal.temporaryLocalReplies)
    XCTAssertFalse(edit.proposal.isEnabled)
    edit.local = false
    XCTAssertEqual(edit.proposal, config)
    var paused = config
    paused.usesLocalModel = true
    paused.temporaryLocalReplies = false
    XCTAssertEqual(edit.applying(to: paused), paused)
  }

  func testSelectedToolIsReadyWhileAnotherVolumeIsSlow() async throws {
    let unblock = DispatchSemaphore(value: 0)
    let blocked = expectation(description: "Waiting for the other volume")
    let guide = SetupGuide(config: .init(isEnabled: false), session: makeSession(ready), purpose: .firstRun,
      skipWelcome: true, resolve: { provider, _ in
        if provider == .claude {
          blocked.fulfill()
          _ = unblock.wait(timeout: .now() + 10)
        }
        return provider == .codex ? URL(filePath: "/test/codex") : nil
      })
    guide.chooseLocal(false)
    guide.selectProvider(.codex)
    let targets = guide.lookupTargets
    let scan = Task { await guide.detectProviders() }
    defer { unblock.signal() }
    await fulfillment(of: [blocked], timeout: 3)
    let deadline = ContinuousClock.now + .seconds(2)
    while !guide.canContinue && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertTrue(guide.canContinue)
    XCTAssertEqual(guide.cli.provider, .codex)
    guide.chooseLocal(true)
    guide.chooseLocal(false)
    XCTAssertEqual(guide.lookupTargets, targets)
    XCTAssertTrue(guide.canContinue)
    guide.selectProvider(.claude)
    XCTAssertTrue(guide.checking(.claude))
    XCTAssertFalse(guide.canContinue)
    guide.selectProvider(.codex)
    XCTAssertEqual(guide.lookupTargets, targets)
    XCTAssertTrue(guide.canContinue)
    unblock.signal()
    await scan.value
  }

  func testCancellingRepeatedScansStopsWaitingWithoutDuplicatingBlockedChecks() async throws {
    let visits = OSAllocatedUnfairLock(initialState: 0)
    let blocked = expectation(description: "One filesystem check started")
    let cancelled = expectation(description: "All cancelled scans returned")
    cancelled.expectedFulfillmentCount = 6
    let release = DispatchSemaphore(value: 0)
    let guide = SetupGuide(config: .init(), session: makeSession(ready), purpose: .edit,
      skipWelcome: true, resolve: { provider, _ in
        if provider == .claude {
          if visits.withLock({ $0 += 1; return $0 }) == 1 { blocked.fulfill() }
          _ = release.wait(timeout: .now() + 10)
        }
        return URL(filePath: "/test/" + provider.command)
      })
    var scans = [Task<Void, Never>]()
    defer { for _ in scans { release.signal() } }
    for attempt in 0..<6 {
      let scan = Task { await guide.detectProviders(); cancelled.fulfill() }
      scans.append(scan)
      if attempt == 0 { await fulfillment(of: [blocked], timeout: 2) }
      await Task.yield()
      let deadline = ContinuousClock.now + .seconds(2)
      while guide.checking(.codex) && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
      }
      XCTAssertNotNil(guide.executable(for: .codex))
      XCTAssertTrue(guide.checking(.claude))
      scan.cancel()
    }
    await fulfillment(of: [cancelled], timeout: 1)
    XCTAssertEqual(visits.withLock { $0 }, 1)
  }

  func testTimeoutReturnsToModelAndLateConfirmationCannotSave() async throws {
    let visits = OSAllocatedUnfairLock(initialState: 0)
    let release = DispatchSemaphore(value: 0)
    let returned = expectation(description: "Stalled filesystem check returned")
    var saves = 0
    let guide = SetupGuide(config: .init(isEnabled: false), session: makeSession(ready), purpose: .firstRun,
      skipWelcome: true, resolve: { provider, _ in
        guard provider == .codex else { return nil }
        if visits.withLock({ $0 += 1; return $0 }) == 2 {
          _ = release.wait(timeout: .now() + 10)
          returned.fulfill()
        }
        return URL(filePath: "/test/codex")
      }, checkTimeout: .milliseconds(250), onFinish: { _ in saves += 1 })
    defer { release.signal() }
    guide.chooseLocal(false)
    await guide.detectProviders()
    guide.advance()
    guide.advance()
    let confirmation = try XCTUnwrap(guide.confirmation)
    await confirmation.value
    XCTAssertFalse(guide.checkingChoice)
    XCTAssertEqual(guide.stage, .model)
    XCTAssertFalse(guide.canContinue)
    XCTAssertEqual(guide.unavailableHint(for: .codex), ExecutableChecks.Result.timedOut.hint(for: .codex))
    await guide.detectProviders()
    XCTAssertEqual(visits.withLock { $0 }, 2)
    XCTAssertEqual(saves, 0)
    release.signal()
    await fulfillment(of: [returned], timeout: 2)
    let deadline = ContinuousClock.now + .seconds(2)
    while !guide.canContinue && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
      await guide.detectProviders()
    }
    XCTAssertTrue(guide.canContinue)
    XCTAssertEqual(saves, 0)
    guide.advance()
    guide.advance()
    await guide.confirmation?.value
    XCTAssertEqual(saves, 1)
    XCTAssertEqual(visits.withLock { $0 }, 4)
  }

  func testToolDiscoveryPreservesPriorityAndIgnoresOldPaths() async throws {
    let unblock = DispatchSemaphore(value: 0)
    let guide = SetupGuide(config: .init(isEnabled: false), session: makeSession(ready), purpose: .firstRun,
      skipWelcome: true, resolve: { provider, path in
        switch provider {
        case .codex: return nil
        case .claude:
          if let path { return URL(filePath: path) }
          _ = unblock.wait(timeout: .now() + 10)
          return URL(filePath: "/test/claude")
        case .gemini: return URL(filePath: "/test/gemini")
        default: return nil
        }
      })
    guide.chooseLocal(false)
    let scan = Task { await guide.detectProviders() }
    defer { unblock.signal() }
    let deadline = ContinuousClock.now + .seconds(2)
    while (guide.checking(.gemini) || guide.checking(.codex)) && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertNotNil(guide.executable(for: .gemini))
    XCTAssertFalse(guide.checking(.codex))
    XCTAssertEqual(guide.cli.provider, .codex)
    guide.selectProvider(.claude)
    guide.setExecutable("/test/selected")
    await guide.detectProviders()
    XCTAssertEqual(guide.executable(for: .claude)?.path, "/test/selected")
    unblock.signal()
    await scan.value
    XCTAssertEqual(guide.executable(for: .claude)?.path, "/test/selected")
    XCTAssertTrue(guide.canContinue)
  }

  func testFinalToolCheckNeverAppliesAnObsoleteChoice() async throws {
    enum Change: CaseIterable { case none, back, close, revoke, switchTool, editApps, replaced }
    for change in Change.allCases {
      let initial = DispatchSemaphore(value: 1)
      let release = DispatchSemaphore(value: 0)
      let waiting = expectation(description: "Final check for \(change)")
      var saves = [AutospeakConfig]()
      let guide = SetupGuide(config: .init(isEnabled: false), session: makeSession(ready), purpose: .firstRun,
        skipWelcome: true, resolve: { provider, _ in
          XCTAssertFalse(Thread.isMainThread)
          guard provider == .codex else { return nil }
          if initial.wait(timeout: .now()) != .success {
            waiting.fulfill()
            _ = release.wait(timeout: .now() + 10)
            if change == .replaced { return URL(filePath: "/test/replaced") }
          }
          return URL(filePath: "/test/codex")
        }, onFinish: { saves.append($0) })
      defer { initial.signal(); release.signal() }
      guide.chooseLocal(false)
      await guide.detectProviders()
      guide.advance()
      XCTAssertEqual(guide.stage, .apps)
      guide.advance()
      let check = try XCTUnwrap(guide.confirmation)
      await fulfillment(of: [waiting], timeout: 3)
      XCTAssertFalse(guide.canContinue)
      guide.advance()
      switch change {
      case .none, .replaced: break
      case .back: guide.back()
      case .close: guide.cancelConfirmation()
      case .revoke:
        guide.updateAccess(.init(accessibility: true, recording: false))
        guide.updateAccess(ready)
      case .switchTool: guide.selectProvider(.claude)
      case .editApps: guide.apps.removeAll()
      }
      XCTAssertTrue(saves.isEmpty)
      release.signal()
      await check.value
      XCTAssertFalse(guide.checkingChoice)
      XCTAssertEqual(saves, change == .none ? [guide.proposal] : [], "\(change)")
      if change == .back || change == .replaced { XCTAssertEqual(guide.stage, .model) }
      if change == .replaced { XCTAssertFalse(guide.canContinue) }
    }
  }

  func testOnlyAnExplicitCLIChoiceSelectsAnAvailableTool() async {
    let guide = SetupGuide(config: .init(isEnabled: false), session: makeSession(ready), purpose: .firstRun,
      resolve: { provider, _ in provider == .claude ? URL(filePath: "/test/claude") : nil })
    guide.advance()
    await guide.detectProviders()
    XCTAssertTrue(guide.local)
    XCTAssertEqual(guide.proposal.provider, .codex)
    guide.chooseLocal(false)
    XCTAssertEqual(guide.cli.provider, .claude)
    XCTAssertTrue(guide.canContinue)
    guide.selectProvider(.codex)
    await guide.detectProviders()
    XCTAssertEqual(guide.cli.provider, .codex)
    XCTAssertFalse(guide.canContinue)
    guide.chooseLocal(true)
    guide.advance()
    guide.session.local = .missing
    guide.advance()
    XCTAssertEqual(guide.stage, .model)
  }

  func testNoImplicitDownloadOrCLIAndMissingInstallRecovery() async {
    let session = makeSession(ready, local: .missing)
    let setup = SetupGuide(config: .init(isEnabled: false), session: session, purpose: .firstRun,
                           resolve: { _, path in path == "/test/llm" ? URL(filePath: "/test/llm") : nil })
    setup.advance()
    XCTAssertTrue(setup.local)
    setup.advance()
    XCTAssertEqual(setup.stage, .model)
    XCTAssertNil(session.downloadTask)
    setup.local = false
    setup.selectProvider(.llm)
    await setup.detectProviders()
    XCTAssertFalse(setup.canContinue)
    setup.setExecutable("/test/llm")
    await setup.detectProviders()
    XCTAssertFalse(setup.canContinue)
    for invalid in ["", "/untrusted", "../test", "--version"] {
      setup.cli.model = invalid
      XCTAssertFalse(setup.canContinue)
    }
    setup.cli.model = "test-model"
    XCTAssertTrue(setup.canContinue)
    setup.advance()
    XCTAssertEqual(setup.stage, .apps)
    XCTAssertEqual(setup.proposal.providerExecutable, "/test/llm")
    XCTAssertEqual(setup.proposal.providerModel, "test-model")
    setup.back()
    setup.setExecutable("")
    XCTAssertFalse(setup.canContinue)
    setup.local = true
    session.local = .ready
    XCTAssertTrue(setup.canContinue)
    XCTAssertEqual(setup.proposal.provider, .codex)
    XCTAssertNil(setup.proposal.providerExecutable)
    XCTAssertNil(session.loginTask)
  }

  func testSwitchingFromLocalToCodexRestoresOnlyTheSelectedModelsSpeed() {
    var config = AutospeakConfig()
    config.codexModel = "one"
    config.inlineSpeed = .fast
    config.usesLocalModel = true
    let guide = SetupGuide(config: config, session: makeSession(ready), purpose: .edit)
    XCTAssertTrue(guide.proposal.refreshesOnDevice)
    guide.chooseLocal(false)
    XCTAssertFalse(guide.proposal.usesLocalModel)
    XCTAssertTrue(guide.proposal.refreshesOnDevice)
    XCTAssertTrue(guide.routingSummary.contains("Automatic replies send chat text to Codex"))
    XCTAssertTrue(guide.routingSummary.contains("Refresh runs on this Mac."))
    XCTAssertEqual(guide.proposal.inlineSpeed, .fast)
    guide.cli.changeModel("two", config: config)
    XCTAssertEqual(guide.proposal.codexModel, "two")
    XCTAssertEqual(guide.proposal.inlineSpeed, .standard)
    guide.chooseLocal(true)
    XCTAssertEqual(guide.proposal, config)
    guide.chooseLocal(false)
    guide.cli.changeModel("one", config: config)
    XCTAssertEqual(guide.proposal.inlineSpeed, .fast)
  }

  func testEditingToolPreservesLocalRefreshEvenWhenTheModelIsMissing() {
    var config = AutospeakConfig()
    config.refreshesOnDevice = true
    let session = makeSession(ready, local: .missing)
    let guide = SetupGuide(config: config, session: session, purpose: .edit)
    guide.selectProvider(.claude)
    let saved = guide.proposal
    XCTAssertFalse(saved.usesLocalModel)
    XCTAssertTrue(saved.refreshesOnDevice)
    XCTAssertEqual(saved.provider, .claude)
    XCTAssertTrue(guide.routingSummary.contains("Refresh (⌥R) needs the local model."))
    XCTAssertTrue(guide.routingSummary.contains("Automatic replies send chat text to Claude Code"))
    guide.automatic = false
    XCTAssertFalse(guide.routingSummary.contains("Automatic replies"))
    XCTAssertTrue(guide.routingSummary.contains("More Details sends chat text to Claude Code."))
    session.local = .ready
    XCTAssertTrue(guide.routingSummary.contains("Refresh runs on this Mac."))
  }

  func testEditingSetupKeepsExplicitRefreshAndChangesMadeElsewhere() {
    var config = AutospeakConfig(enabledApps: [.discord, .messages])
    config.refreshesOnDevice = false
    let guide = SetupGuide(config: config, session: makeSession(ready), purpose: .edit)
    guide.chooseLocal(true)
    XCTAssertTrue(guide.proposal.usesLocalModel)
    XCTAssertFalse(guide.proposal.refreshesOnDevice)
    XCTAssertTrue(guide.routingSummary.contains("Refresh and More Details send chat text to Codex."))
    guide.apps.insert(.instagram)
    var changed = config
    changed.conversation.automaticSuggestions = false
    changed.enabledApps.remove(.discord)
    changed.isEnabled = false
    let result = guide.applying(to: changed)
    XCTAssertFalse(result.isEnabled)
    XCTAssertFalse(result.conversation.automaticSuggestions)
    XCTAssertEqual(result.enabledApps, [.messages, .instagram])
    XCTAssertFalse(result.refreshesOnDevice)

    guide.chooseLocal(false)
    guide.selectProvider(.claude)
    changed.setInlineRoute(onDevice: true)
    changed.refreshesOnDevice = true
    let updated = guide.applying(to: changed)
    XCTAssertEqual(updated.provider, .claude)
    XCTAssertTrue(updated.usesLocalModel)
    XCTAssertTrue(updated.refreshesOnDevice)
  }

  func testLocalChoiceUsesSavedProviderPathAndRefreshRoute() async {
    var config = AutospeakConfig(isEnabled: false)
    config.provider = .claude
    config.providerExecutable = "/test/saved"
    config.usesLocalModel = true
    config.refreshWithCodex = true
    let guide = SetupGuide(config: config, session: makeSession(ready), purpose: .edit,
                           resolve: { provider, path in
      provider == .claude && path == "/test/edited" ? URL(filePath: "/test/edited") : nil
    })
    guide.chooseLocal(false)
    guide.setExecutable("/test/edited")
    await guide.detectProviders()
    XCTAssertNotNil(guide.executable(for: .claude))
    guide.chooseLocal(true)
    XCTAssertTrue(guide.checking(.claude))
    await guide.detectProviders()
    XCTAssertNil(guide.executable(for: .claude))
    XCTAssertEqual(guide.proposal.providerExecutable, "/test/saved")
    XCTAssertEqual(guide.localRoutingNote, "Refresh and More Details require a command-line tool.")
    guide.chooseLocal(false)
    await guide.detectProviders()
    XCTAssertNotNil(guide.executable(for: .claude))
    XCTAssertEqual(guide.proposal.providerExecutable, "/test/edited")
  }

  private final class PracticeControl: NSButton {
    override var acceptsFirstResponder: Bool { true }
  }

  private func makePracticeWindow() -> (SetupGuide, SetupWindow, SetupExampleFocusView, NSButton) {
    _ = NSApplication.shared
    let setup = SetupGuide(config: .init(isEnabled: false), session: makeSession(ready), purpose: .firstRun)
    let window = SetupWindow.make(setup)
    // Use native responders without rendering, showing a window, or depending on system focus settings.
    let content = NSView(frame: CGRect(origin: .zero, size: SetupWindow.size))
    window.contentView = content
    let preview = SetupExampleFocusView(frame: CGRect(x: 0, y: 0, width: 200, height: 80))
    let control = PracticeControl(frame: CGRect(x: 0, y: 100, width: 100, height: 30))
    content.addSubview(preview)
    content.addSubview(control)
    XCTAssertTrue(window.makeFirstResponder(preview))
    return (setup, window, preview, control)
  }

  private func practiceKey(_ window: SetupWindow, _ flags: NSEvent.ModifierFlags = [],
                           type: NSEvent.EventType = .keyDown, repeated: Bool = false,
                           keyCode: UInt16 = 48) throws -> NSEvent {
    try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
      timestamp: 10, windowNumber: window.windowNumber, context: nil, characters: "\t",
      charactersIgnoringModifiers: "\t", isARepeat: repeated, keyCode: keyCode))
  }

  private func routePracticeKey(_ window: SetupWindow, _ flags: NSEvent.ModifierFlags = [],
                                type: NSEvent.EventType = .keyDown, repeated: Bool = false,
                                voiceOver: Bool = false, keyboardAccess: Bool = false,
                                sheet: Bool = false) throws -> Bool {
    window.handleExampleKey(try practiceKey(window, flags, type: type, repeated: repeated),
      voiceOverEnabled: voiceOver, fullKeyboardAccessEnabled: keyboardAccess, hasSheet: sheet)
  }

  func testWelcomeWindowAssignsTheFirstTabToItsRealExample() throws {
    _ = NSApplication.shared
    let guide = SetupGuide(config: .init(isEnabled: false), session: makeSession(ready), purpose: .firstRun)
    let window = SetupWindow.make(guide)
    defer { window.close() }
    if NSWorkspace.shared.isVoiceOverEnabled || NSApplication.shared.isFullKeyboardAccessEnabled {
      XCTAssertFalse(window.firstResponder is SetupExampleFocusView)
      return
    }
    XCTAssertTrue(window.firstResponder is SetupExampleFocusView)
    window.sendEvent(try practiceKey(window, .option))
    window.sendEvent(try practiceKey(window, .option, type: .keyUp))
    XCTAssertEqual(guide.example.index, 1)
    window.sendEvent(try practiceKey(window))
    window.sendEvent(try practiceKey(window, type: .keyUp))
    XCTAssertTrue(guide.example.accepted)
    XCTAssertEqual(guide.stage, .welcome)
  }

  func testPracticeKeysOnlyChangeTheFocusedLocalExample() throws {
    let (setup, window, _, _) = makePracticeWindow()
    defer { window.close() }
    let first = setup.example.text
    XCTAssertTrue(try routePracticeKey(window, .option))
    XCTAssertTrue(try routePracticeKey(window, .option, repeated: true))
    XCTAssertNotEqual(setup.example.text, first)
    XCTAssertEqual(setup.example.index, 1)
    XCTAssertTrue(try routePracticeKey(window, .option, type: .keyUp))
    XCTAssertTrue(try routePracticeKey(window))
    XCTAssertTrue(setup.example.accepted)
    XCTAssertTrue(try routePracticeKey(window, repeated: true))
    XCTAssertTrue(try routePracticeKey(window, .shift, repeated: true))
    XCTAssertTrue(try routePracticeKey(window, type: .keyUp))
    XCTAssertFalse(try routePracticeKey(window, repeated: true))
    XCTAssertFalse(try routePracticeKey(window))
    setup.example.next()
    XCTAssertFalse(setup.example.accepted)
    XCTAssertEqual(setup.example.index, 1)
    XCTAssertEqual(setup.stage, .welcome)
    XCTAssertFalse(setup.original.isEnabled)
    XCTAssertNil(setup.session.downloadTask)
    XCTAssertNil(setup.session.loginTask)
    XCTAssertTrue(setup.requested.isEmpty)
  }

  func testFirstPracticeTabAcceptsWithoutCyclingAndEachPhysicalPressCanCycleOnce() throws {
    let (setup, window, _, _) = makePracticeWindow()
    defer { window.close() }
    let first = setup.example.text
    XCTAssertTrue(try routePracticeKey(window, [.capsLock, .numericPad]))
    XCTAssertTrue(setup.example.accepted)
    XCTAssertEqual(setup.example.text, first)
    XCTAssertEqual(setup.example.index, 0)
    XCTAssertTrue(try routePracticeKey(window, type: .keyUp))
    setup.example.next()
    for index in [1, 2, 0] {
      XCTAssertTrue(try routePracticeKey(window, .option))
      XCTAssertTrue(try routePracticeKey(window, .option, repeated: true))
      XCTAssertEqual(setup.example.index, index)
      XCTAssertFalse(setup.example.accepted)
      XCTAssertTrue(try routePracticeKey(window, .option, type: .keyUp))
      XCTAssertFalse(try routePracticeKey(window, .option, repeated: true))
    }
  }

  func testPracticeWindowPassesMouseEventsWithoutReadingKeyboardProperties() throws {
    let (setup, window, _, _) = makePracticeWindow()
    defer { window.close() }
    let mouse = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: 10, y: 10),
      modifierFlags: [], timestamp: 10, windowNumber: window.windowNumber, context: nil,
      eventNumber: 1, clickCount: 0, pressure: 0))
    window.sendEvent(mouse)
    XCTAssertFalse(window.handleExampleKey(mouse, voiceOverEnabled: false,
      fullKeyboardAccessEnabled: false, hasSheet: false))
    XCTAssertFalse(setup.example.accepted)
    XCTAssertEqual(setup.example.index, 0)
    XCTAssertTrue(try routePracticeKey(window, .option))
    window.sendEvent(mouse)
    XCTAssertFalse(window.handleExampleKey(mouse, voiceOverEnabled: false,
      fullKeyboardAccessEnabled: false, hasSheet: false))
    XCTAssertTrue(try routePracticeKey(window, .option, repeated: true))
    XCTAssertTrue(try routePracticeKey(window, type: .keyUp))
    XCTAssertEqual(setup.example.index, 1)
  }

  func testPracticeTabLeavesOtherControlsAndUnclaimedRepeatsToNativeNavigation() throws {
    let (setup, window, preview, control) = makePracticeWindow()
    defer { window.close() }
    let navigationFlags: [NSEvent.ModifierFlags] = [[], .option, .shift, [.option, .shift]]
    for flags in navigationFlags {
      XCTAssertTrue(window.makeFirstResponder(control))
      XCTAssertFalse(try routePracticeKey(window, flags))
      XCTAssertTrue(window.firstResponder === control)
      XCTAssertTrue(window.makeFirstResponder(preview))
      XCTAssertFalse(try routePracticeKey(window, flags, repeated: true))
      XCTAssertFalse(try routePracticeKey(window, flags, type: .keyUp))
    }
    let modifiedFlags: [NSEvent.ModifierFlags] = [.shift, .command, .control, .function,
      [.option, .shift], [.option, .command], [.option, .control]]
    for flags in modifiedFlags {
      XCTAssertFalse(try routePracticeKey(window, flags))
      XCTAssertFalse(try routePracticeKey(window, flags, repeated: true))
      XCTAssertFalse(try routePracticeKey(window, flags, type: .keyUp))
    }
    XCTAssertFalse(window.handleExampleKey(try practiceKey(window, keyCode: 36),
      voiceOverEnabled: false, fullKeyboardAccessEnabled: false, hasSheet: false))
    XCTAssertEqual(setup.example.index, 0)
    XCTAssertFalse(setup.example.accepted)
  }

  func testPracticeTabPreservesAccessibilityAndSheetNavigation() throws {
    for (voiceOver, keyboardAccess, sheet) in [(true, false, false), (false, true, false), (false, false, true)] {
      let (setup, window, _, _) = makePracticeWindow()
      defer { window.close() }
      let flagsToCheck: [NSEvent.ModifierFlags] = [[], .option]
      for flags in flagsToCheck {
        XCTAssertFalse(try routePracticeKey(window, flags, voiceOver: voiceOver,
          keyboardAccess: keyboardAccess, sheet: sheet))
        XCTAssertFalse(try routePracticeKey(window, flags, repeated: true))
        XCTAssertFalse(try routePracticeKey(window, flags, type: .keyUp))
      }
      XCTAssertEqual(setup.example.index, 0)
      XCTAssertFalse(setup.example.accepted)
      XCTAssertTrue(try routePracticeKey(window, .option))
      XCTAssertTrue(try routePracticeKey(window, .option, repeated: true, voiceOver: voiceOver,
        keyboardAccess: keyboardAccess, sheet: sheet))
      XCTAssertEqual(setup.example.index, 1)
      XCTAssertTrue(try routePracticeKey(window, type: .keyUp, voiceOver: voiceOver,
        keyboardAccess: keyboardAccess, sheet: sheet))
      XCTAssertFalse(try routePracticeKey(window, .option, voiceOver: voiceOver,
        keyboardAccess: keyboardAccess, sheet: sheet))
    }
  }

  func testOwnedPracticeTabStaysConsumedAcrossFocusAndStageChangesUntilRelease() throws {
    let (setup, window, preview, control) = makePracticeWindow()
    defer { window.close() }
    XCTAssertTrue(try routePracticeKey(window, .option))
    XCTAssertTrue(window.makeFirstResponder(control))
    XCTAssertTrue(try routePracticeKey(window, .option, repeated: true))
    setup.advance()
    XCTAssertEqual(setup.stage, .model)
    XCTAssertTrue(try routePracticeKey(window, repeated: true))
    XCTAssertTrue(try routePracticeKey(window, type: .keyUp))
    XCTAssertFalse(try routePracticeKey(window, .option))
    setup.back()
    XCTAssertEqual(setup.stage, .welcome)
    XCTAssertTrue(window.makeFirstResponder(preview))
    XCTAssertFalse(try routePracticeKey(window, .option, repeated: true))
    XCTAssertFalse(try routePracticeKey(window, type: .keyUp))
    XCTAssertTrue(try routePracticeKey(window))
    XCTAssertTrue(setup.example.accepted)
    XCTAssertEqual(setup.example.index, 1)
    XCTAssertTrue(window.makeFirstResponder(control))
    XCTAssertTrue(try routePracticeKey(window, repeated: true))
    XCTAssertTrue(try routePracticeKey(window, type: .keyUp))
    XCTAssertFalse(try routePracticeKey(window))
    // A release in another window must not leave the next fresh press owned.
    setup.example.next()
    XCTAssertTrue(window.makeFirstResponder(preview))
    XCTAssertTrue(try routePracticeKey(window, .option))
    XCTAssertTrue(window.makeFirstResponder(control))
    XCTAssertFalse(try routePracticeKey(window))
    XCTAssertFalse(try routePracticeKey(window, repeated: true))
    XCTAssertFalse(try routePracticeKey(window, type: .keyUp))
  }

  func testDownloadCancellationRecoveryAndChecksumFailure() async throws {
    let session = makeSession(ready, local: .missing)
    session.downloadModel { _ in try await Task.sleep(for: .seconds(5)) }
    let first = try XCTUnwrap(session.downloadTask)
    session.downloadModel { _ in XCTFail("Duplicate download") }
    first.cancel()
    await first.value
    XCTAssertNil(session.downloadTask)
    XCTAssertNil(session.downloadProgress)
    XCTAssertNil(session.downloadIssue)
    XCTAssertEqual(session.local, .missing)
    session.downloadModel { _ in throw URLError(.notConnectedToInternet) }
    await session.downloadTask?.value
    XCTAssertNotNil(session.downloadIssue)
    session.downloadModel { report in
      report(.downloading(64))
      report(.verifying)
    }
    await session.downloadTask?.value
    XCTAssertEqual(session.local, .ready)
    XCTAssertTrue(session.modelVerified)
    XCTAssertNil(session.downloadIssue)
    session.checkModel { throw URLError(.cannotDecodeContentData) }
    await session.downloadTask?.value
    XCTAssertFalse(session.modelVerified)
    XCTAssertTrue(session.needsRepair)
    XCTAssertEqual(session.local, .missing)
    session.downloadModel { _ in }
    await session.downloadTask?.value
    XCTAssertEqual(session.local, .ready)
    XCTAssertFalse(session.needsRepair)
    XCTAssertTrue(session.modelVerified)
    XCTAssertNil(session.downloadProgress)
  }
}
