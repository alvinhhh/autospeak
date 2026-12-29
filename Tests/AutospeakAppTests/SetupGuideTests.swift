import AppKit
import AutospeakCore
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
    XCTAssertFalse(ConfigStore.load(defaults).corruptedSavedData)
    for invalid in ["not a profile", Data([0, 1]), 123] as [Any] {
      defaults.set(invalid, forKey: ConfigStore.key)
      let loaded = ConfigStore.load(defaults)
      XCTAssertTrue(loaded.corruptedSavedData)
      XCTAssertFalse(loaded.config.isEnabled)
      XCTAssertFalse(loaded.config.attachScreenshotForDetails)
    }
    var profile = AutospeakConfig()
    profile.temporaryLocalReplies = true
    profile.inlineSpeed = .fast
    defaults.set(try JSONEncoder().encode(profile), forKey: ConfigStore.key)
    XCTAssertEqual(ConfigStore.load(defaults).config, profile)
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
    XCTAssertNotNil(guide.found?[.claude])
    guide.chooseLocal(true)
    XCTAssertNil(guide.found)
    await guide.detectProviders()
    XCTAssertNil(guide.found?[.claude])
    XCTAssertEqual(guide.proposal.providerExecutable, "/test/saved")
    XCTAssertEqual(guide.localRoutingNote, "Refresh and More Details require a command-line tool.")
    guide.chooseLocal(false)
    await guide.detectProviders()
    XCTAssertNotNil(guide.found?[.claude])
    XCTAssertEqual(guide.proposal.providerExecutable, "/test/edited")
  }

  func testPracticeKeysOnlyChangeTheLocalExample() throws {
    _ = NSApplication.shared
    let setup = SetupGuide(config: .init(isEnabled: false), session: makeSession(ready), purpose: .firstRun)
    let window = SetupWindow.make(setup)
    defer { window.close() }
    func tab(_ flags: NSEvent.ModifierFlags, repeated: Bool = false) throws {
      let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: 10, windowNumber: window.windowNumber, context: nil, characters: "\t",
        charactersIgnoringModifiers: "\t", isARepeat: repeated, keyCode: 48))
      window.sendEvent(event)
    }
    if NSWorkspace.shared.isVoiceOverEnabled { throw XCTSkip("VoiceOver keeps native Tab navigation.") }
    let first = setup.example.text
    try tab(.option)
    try tab(.option, repeated: true)
    XCTAssertNotEqual(setup.example.text, first)
    XCTAssertEqual(setup.example.index, 1)
    try tab([])
    XCTAssertTrue(setup.example.accepted)
    setup.example.next()
    XCTAssertFalse(setup.example.accepted)
    XCTAssertEqual(setup.example.index, 1)
    XCTAssertEqual(setup.stage, .welcome)
    XCTAssertFalse(setup.original.isEnabled)
    XCTAssertNil(setup.session.downloadTask)
    XCTAssertNil(setup.session.loginTask)
    XCTAssertTrue(setup.requested.isEmpty)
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
