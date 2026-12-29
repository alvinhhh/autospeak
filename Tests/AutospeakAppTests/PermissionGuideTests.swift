import AppKit
import AutospeakCore
import SwiftUI
import XCTest
@testable import AutospeakApp

@MainActor final class PermissionGuideTests: XCTestCase {
  private let url = URL(filePath: "/Users/Test User/Applications/Autospeak.app", directoryHint: .isDirectory)
  private let both = SystemAccess(accessibility: true, recording: true)
  private let neither = SystemAccess(accessibility: false, recording: false)

  private func session(_ access: SystemAccess) -> SettingsSession {
    SettingsSession(config: .init(isEnabled: false), page: .setup, access: access, local: .ready, models: [])
  }

  func testCancelledPromptRetriesInSettingsAndKeepsSettingsAvailableDuringRecovery() {
    for permission in MacPermission.allCases {
      let access = SystemAccess(accessibility: permission == .screen, recording: permission != .screen)
      var prompts = [MacPermission]()
      var links = [URL]()
      var guides = [MacPermission]()
      let state = SettingsSession(config: .init(), page: .setup, access: access, local: .ready, models: [],
        requestAccessibility: { prompts.append(.accessibility) }, requestRecording: { prompts.append(.screen) })
      let guide = SetupGuide(config: .init(), session: state, purpose: .firstRun, skipWelcome: true,
        appURL: url, openURL: { links.append($0); return true },
        relaunch: { _ in XCTFail("Settings must not restart Autospeak"); return false },
        resetPermission: { _ in XCTFail("No confirmation"); return false },
        onShowDragGuide: { guides.append($0); XCTAssertEqual($1, self.url) })
      XCTAssertEqual(guide.permissionAction, .request(permission))
      XCTAssertTrue(guide.permissionAction?.title.hasPrefix("Request ") == true)
      guide.advance()
      XCTAssertEqual(prompts, [permission])
      XCTAssertTrue(links.isEmpty)
      XCTAssertEqual(guide.permissionAction, .settings)
      XCTAssertFalse(guide.canReset)
      guide.advance()
      XCTAssertEqual(links, [permission.settingsURL])
      XCTAssertEqual(guide.permissionAction, .settings)
      guide.recheck()
      XCTAssertEqual(guide.permissionAction?.title, "Quit & Reopen")
      XCTAssertTrue(guide.canReset)
      guide.openSettings(for: permission == .screen ? .accessibility : .screen)
      guide.openSettings(for: permission)
      XCTAssertEqual(links, [permission.settingsURL, permission.settingsURL])
      XCTAssertEqual(prompts, [permission])
      XCTAssertEqual(guides, [permission, permission, permission])
      XCTAssertFalse(guide.recovering)
      guide.updateAccess(both)
      guide.openSettings(for: permission)
      XCTAssertEqual(links.count, 2)
      XCTAssertNil(guide.permissionAction)
    }
  }

  func testRecoveryWithoutRelaunchKeepsSettingsPrimary() {
    let launch: (URL) async -> Bool = { _ in XCTFail("Missing app URL"); return false }
    for bundled in [false, true] {
      var links = [URL]()
      let guide = SetupGuide(config: .init(), session: session(neither), purpose: .repair, asked: [.screen],
        appURL: bundled ? url : nil, openURL: { links.append($0); return true },
        relaunch: bundled ? nil : launch)
      guide.recheck()
      XCTAssertFalse(guide.canRestart || guide.canReset)
      XCTAssertEqual(guide.permissionAction?.title, "Open System Settings")
      guide.advance()
      XCTAssertEqual(links, [MacPermission.screen.settingsURL])
    }
  }

  func testCheckBeforeFirstRequestCannotSkipPromptOrPromoteRestartAfterCancellation() {
    var prompts = 0
    let state = SettingsSession(config: .init(), page: .setup, access: neither, local: .ready, models: [],
      requestRecording: { prompts += 1 })
    let guide = SetupGuide(config: .init(), session: state, purpose: .repair, appURL: url,
      openURL: { _ in XCTFail("First request must use the native prompt"); return false },
      relaunch: { _ in XCTFail("No check after requesting access"); return false })
    guide.recheck()
    XCTAssertEqual(guide.permissionAction, .request(.screen))
    guide.advance()
    XCTAssertEqual(prompts, 1)
    XCTAssertEqual(guide.permissionAction, .settings)
    XCTAssertFalse(guide.needsRestart)
  }

  func testFastRevocationDuringCheckOrRestartDoesNotCarryRecoveryToNextVisit() {
    for duringRestart in [false, true] {
      var revoke = false
      weak var current: SetupGuide?
      let guide = SetupGuide(config: .init(), session: session(neither), purpose: .repair,
        asked: [.screen], appURL: url, openURL: { _ in XCTFail("Stale action"); return false },
        relaunch: { _ in XCTFail("Stale relaunch"); return false },
        onRecheck: {
          if revoke {
            current?.updateAccess(self.both)
            current?.updateAccess(self.neither)
          }
        })
      current = guide
      if duringRestart {
        guide.recheck()
        XCTAssertEqual(guide.permissionAction, .restart)
      }
      revoke = true
      if duringRestart { guide.advance() } else { guide.recheck() }
      XCTAssertEqual(guide.stage, .screen)
      XCTAssertEqual(guide.permissionAction, .settings)
      XCTAssertFalse(guide.needsRestart || guide.recovering)
      XCTAssertTrue(guide.requested.isEmpty)
    }
  }

  func testDragGivesTheDestinationTheOriginalApplicationURL() throws {
    let item = try XCTUnwrap(ApplicationDrag.Icon.item(for: url))
    let writer = try XCTUnwrap(item.item as? NSPasteboardItem)
    XCTAssertEqual(writer.types, [.fileURL])
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    XCTAssertTrue(board.writeObjects([writer]))
    // AppKit adds compatibility types when the item enters a pasteboard.
    XCTAssertTrue(board.types?.contains(.fileURL) == true)
    XCTAssertEqual(board.string(forType: .fileURL), url.absoluteString)
    let objects = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    XCTAssertEqual((objects?.first as? URL)?.path, url.path)
    XCTAssertNil(ApplicationDrag.Icon.item(for: URL(filePath: "/tmp/AutospeakApp")))
    XCTAssertNil(ApplicationDrag.Icon.item(for: try XCTUnwrap(URL(string: "https://example.com/Autospeak.app"))))
  }

  func testGuideNeedsAUserRequestAndTheCurrentApp() {
    var shown = [MacPermission]()
    var links = [URL]()
    var canOpen = false
    let guide = SetupGuide(config: .init(), session: session(neither), purpose: .repair,
      asked: [.screen], appURL: url, openURL: { links.append($0); return canOpen },
      onShowDragGuide: { permission, app in
        XCTAssertEqual(app, self.url)
        shown.append(permission)
      })
    guide.recheck()
    XCTAssertTrue(shown.isEmpty)
    guide.advance()
    XCTAssertTrue(guide.openFailed)
    XCTAssertTrue(shown.isEmpty)
    canOpen = true
    guide.advance()
    XCTAssertEqual(links, [MacPermission.screen.settingsURL, MacPermission.screen.settingsURL])
    XCTAssertEqual(shown, [.screen])
    guide.updateAccess(.init(accessibility: false, recording: true))
    XCTAssertFalse(guide.needsRestart)
    guide.advance()
    XCTAssertEqual(shown, [.screen, .accessibility])
    guide.updateAccess(both)
    XCTAssertEqual(guide.stage, .apps)
    XCTAssertFalse(guide.canReset)
    let unbundled = SetupGuide(config: .init(), session: session(neither), purpose: .repair,
      appURL: nil, onShowDragGuide: { _, _ in XCTFail("Missing app URL") })
    unbundled.advance()
    unbundled.recheck()
    XCTAssertFalse(unbundled.canReset)
  }

  func testResetCannotTargetOtherAppsOrServices() {
    for permission in MacPermission.allCases {
      let expected = permission == .screen ? "ScreenCapture" : "Accessibility"
      XCTAssertEqual(PermissionReset.arguments(for: permission, bundle: "com.alvin.autospeak"),
                     ["reset", expected, "com.alvin.autospeak"])
      for other in [nil, "", "org.example.test", "com.alvin.autospeak.beta"] {
        XCTAssertNil(PermissionReset.arguments(for: permission, bundle: other))
      }
    }
  }

  func testStaleGrantRecoveryResetsOnlyOneEntryAndRelaunchesOnce() async throws {
    for permission in MacPermission.allCases {
      let original = AutospeakConfig(isEnabled: false, enabledApps: [.discord])
      let access = SystemAccess(accessibility: permission == .screen, recording: permission != .screen)
      var reset = [MacPermission]()
      var opened = [URL]()
      var pending: CheckedContinuation<Bool, Never>?
      let guide = SetupGuide(config: original, session: session(access), purpose: .repair,
        asked: Set(MacPermission.allCases), appURL: url, openURL: { _ in true },
        relaunch: { opened.append($0); return true },
        resetPermission: { p in
          reset.append(p)
          return await withCheckedContinuation { pending = $0 }
        })
      XCTAssertFalse(guide.canReset)
      guide.advance()
      guide.resetAndRestart(permission)
      guide.recheck()
      XCTAssertTrue(guide.canReset)
      guide.resetAndRestart(permission == .screen ? .accessibility : .screen)
      XCTAssertFalse(guide.recovering)
      XCTAssertTrue(reset.isEmpty && opened.isEmpty)
      guide.resetAndRestart(permission)
      guide.resetAndRestart(permission)
      guide.restart()
      guide.advance()
      XCTAssertFalse(guide.canContinue)
      for _ in 0..<200 where pending == nil { await Task.yield() }
      XCTAssertEqual(reset, [permission])
      XCTAssertTrue(opened.isEmpty)
      try XCTUnwrap(pending).resume(returning: true)
      for _ in 0..<200 where guide.recovering { await Task.yield() }
      XCTAssertEqual(opened, [url])
      XCTAssertFalse(guide.recovering || guide.resetFailed)
      XCTAssertFalse(guide.session.access.ready)
      XCTAssertEqual(guide.proposal, original)
      guide.updateAccess(both)
      XCTAssertEqual(guide.stage, .apps)
    }
  }

  func testGrantDuringConfirmationOrFailureDoesNotRelaunch() async {
    var grant = false
    var resets = 0
    weak var current: SetupGuide?
    let guide = SetupGuide(config: .init(), session: session(neither), purpose: .repair,
      appURL: url, relaunch: { _ in XCTFail("Unexpected relaunch"); return false },
      resetPermission: { _ in resets += 1; return false },
      onRecheck: { if grant { current?.updateAccess(.init(accessibility: false, recording: true)) } })
    current = guide
    guide.recheck()
    guide.resetAndRestart(.screen)
    for _ in 0..<200 where guide.resetting { await Task.yield() }
    XCTAssertEqual(resets, 1)
    XCTAssertTrue(guide.resetFailed)
    XCTAssertTrue(guide.canContinue)
    grant = true
    guide.resetAndRestart(.screen)
    XCTAssertEqual(guide.stage, .accessibility)
    XCTAssertFalse(guide.resetFailed || guide.canReset)
    XCTAssertEqual(resets, 1)
    XCTAssertTrue(guide.requested.isEmpty)
  }

  func testResetResultCannotRestartOrShowAnErrorOnTheNextStep() async throws {
    for succeeded in [true, false] {
      var pending: CheckedContinuation<Bool, Never>?
      let guide = SetupGuide(config: .init(), session: session(neither), purpose: .repair,
        appURL: url, relaunch: { _ in XCTFail("Already on the next step"); return false },
        resetPermission: { permission in
          XCTAssertEqual(permission, .screen)
          return await withCheckedContinuation { pending = $0 }
        })
      guide.recheck()
      guide.resetAndRestart(.screen)
      for _ in 0..<200 where pending == nil { await Task.yield() }
      guide.updateAccess(.init(accessibility: false, recording: true))
      try XCTUnwrap(pending).resume(returning: succeeded)
      for _ in 0..<200 where guide.recovering { await Task.yield() }
      XCTAssertEqual(guide.stage, .accessibility)
      XCTAssertTrue(guide.canContinue)
      XCTAssertFalse(guide.needsRestart || guide.canReset || guide.resetFailed || guide.restartFailed)
    }
  }

  func testResetDoesNotRunIfAccessChangesBeforeTheTaskStarts() async {
    var resets = 0
    let guide = SetupGuide(config: .init(), session: session(neither), purpose: .repair,
      appURL: url, relaunch: { _ in XCTFail("Access already restored"); return false },
      resetPermission: { _ in resets += 1; return true })
    guide.recheck()
    guide.resetAndRestart(.screen)
    guide.updateAccess(both)
    for _ in 0..<200 where guide.recovering { await Task.yield() }
    XCTAssertEqual(resets, 0)
    XCTAssertEqual(guide.stage, .apps)
    XCTAssertFalse(guide.recovering || guide.resetFailed)
  }

  func testResetResultCannotAffectANewVisitToTheSamePermission() async throws {
    for succeeded in [true, false] {
      var pending: CheckedContinuation<Bool, Never>?
      let guide = SetupGuide(config: .init(), session: session(neither), purpose: .repair,
        appURL: url, relaunch: { _ in XCTFail("This is a different permission visit"); return false },
        resetPermission: { _ in await withCheckedContinuation { pending = $0 } })
      guide.recheck()
      guide.resetAndRestart(.screen)
      for _ in 0..<200 where pending == nil { await Task.yield() }
      guide.updateAccess(.init(accessibility: false, recording: true))
      guide.updateAccess(neither)
      try XCTUnwrap(pending).resume(returning: succeeded)
      for _ in 0..<200 where guide.recovering { await Task.yield() }
      XCTAssertEqual(guide.stage, .screen)
      XCTAssertFalse(guide.recovering || guide.resetFailed || guide.restartFailed || guide.needsRestart)
    }
  }

  func testRelaunchFailureCannotAffectANewVisitToTheSamePermission() async throws {
    var pending: CheckedContinuation<Bool, Never>?
    let guide = SetupGuide(config: .init(), session: session(neither), purpose: .repair,
      appURL: url, relaunch: { _ in await withCheckedContinuation { pending = $0 } })
    guide.recheck()
    guide.restart()
    for _ in 0..<200 where pending == nil { await Task.yield() }
    guide.updateAccess(.init(accessibility: false, recording: true))
    guide.updateAccess(neither)
    guide.recheck()
    try XCTUnwrap(pending).resume(returning: false)
    for _ in 0..<200 where guide.recovering { await Task.yield() }
    XCTAssertFalse(guide.recovering || guide.restartFailed)
  }

  private func window(_ bounds: CGRect, title: String? = nil, pid: pid_t = 45, layer: Int = 0) -> NSDictionary {
    let row: NSMutableDictionary = [
      kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
      kCGWindowBounds as String: bounds.dictionaryRepresentation
    ]
    if let title { row[kCGWindowName as String] = title }
    return row
  }

  private func locate(_ windows: [NSDictionary], permission: MacPermission = .screen, translated: [String] = []) -> CGRect? {
    PermissionPlacement.settingsWindow(in: windows, pid: 45, primaryTop: 900,
      titles: permission.pane.titles + translated)?.frame
  }

  func testDragGuideUsesTheSetupLabelAndOnlyAliasesForTheRequestedPane() throws {
    let bounds = CGRect(x: 140, y: 100, width: 740, height: 640)
    for permission in MacPermission.allCases {
      let other: MacPermission = permission == .screen ? .accessibility : .screen
      XCTAssertEqual(permission.name, permission.pane.name)
      XCTAssertTrue(permission.pane.titles.contains(permission.name))
      for title in permission.pane.titles {
        let windows = [window(bounds, title: title)]
        let pane = try XCTUnwrap(PermissionPlacement.settingsWindow(
          in: windows, pid: 45, primaryTop: 900, titles: permission.pane.titles))
        XCTAssertTrue(pane.identified)
        XCTAssertNil(locate(windows, permission: other))
        XCTAssertNil(locate([window(bounds, title: title + " Shortcuts")], permission: permission))
      }
    }
  }

  func testMissingSystemResourcesKeepEnglishPermissionNames() {
    let screen = PermissionPane.screenRecording(in: nil)
    let control = PermissionPane.deviceControl(in: nil)
    XCTAssertEqual(screen.name, "Screen & System Audio Recording")
    XCTAssertTrue(screen.titles.contains("Screen Recording"))
    if #available(macOS 27, *) {
      XCTAssertEqual(control.name, "Device Control and Data Access")
    } else {
      XCTAssertEqual(control.name, "Accessibility")
    }
    XCTAssertTrue(control.titles.contains("Accessibility"))
    XCTAssertTrue(control.titles.contains("Device Control and Data Access"))
  }

  func testSettingsGeometryUsesTheUpperListOnEachDisplay() throws {
    for screen in [CGRect(x: 0, y: 50, width: 1440, height: 850),
                   CGRect(x: -1680, y: 240, width: 1680, height: 990),
                   CGRect(x: 100, y: -720, width: 1024, height: 680),
                   CGRect(x: 40.5, y: 900.5, width: 1280, height: 799)] {
      for offset in [0, (screen.width - 740) / 2, screen.width - 740] {
        let settings = CGRect(x: screen.minX + offset, y: screen.minY + 20, width: 740, height: screen.height - 40)
        let bounds = CGRect(x: settings.minX, y: 900 - settings.maxY, width: settings.width, height: settings.height)
        let frame = try XCTUnwrap(locate([window(bounds)]))
        XCTAssertEqual(frame, settings)
        let layout = try XCTUnwrap(PermissionPlacement(settings: frame, visible: screen))
        XCTAssertEqual(layout.tile.size, PermissionPlacement.tileSize)
        XCTAssertTrue(screen.insetBy(dx: 10, dy: 10).contains(layout.tile))
        XCTAssertTrue(screen.contains(layout.arrow))
        XCTAssertLessThan(layout.tile.maxX, settings.minX + 210)
        let tip = CGPoint(x: layout.arrow.minX + layout.curve.end.x, y: layout.arrow.maxY - layout.curve.end.y)
        XCTAssertTrue(settings.contains(tip))
        XCTAssertGreaterThan(tip.x, settings.minX + 245)
        XCTAssertLessThan(tip.x, settings.maxX - 95)
        XCTAssertTrue((142...212).contains(settings.maxY - tip.y))
        XCTAssertEqual(layout.curve.point(0), layout.curve.start)
        XCTAssertEqual(layout.curve.point(1), layout.curve.end)
        for t in stride(from: CGFloat(0), through: 1, by: 0.05) {
          let p = layout.curve.point(t)
          XCTAssertTrue(CGRect(origin: .zero, size: layout.arrow.size).insetBy(dx: 20, dy: 20).contains(p))
        }
      }
    }
    let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    XCTAssertNil(PermissionPlacement(settings: display.offsetBy(dx: 1440, dy: 0), visible: display))
    XCTAssertNil(PermissionPlacement(settings: CGRect(x: 40, y: 40, width: 481, height: 246), visible: display))
  }

  func testGuideRequiresRoomForBothPanelsOnOneDisplay() throws {
    let left = CGRect(x: -1280, y: 0, width: 1280, height: 800)
    let right = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let split = CGRect(x: -350, y: 50, width: 740, height: 680)
    XCTAssertNil(PermissionPlacement(settings: split, visible: left))
    XCTAssertNil(PermissionPlacement(settings: split, visible: right))

    let edge = CGRect(x: -20.5, y: 0, width: 510, height: 310)
    let layout = try XCTUnwrap(PermissionPlacement(settings: edge, visible: right))
    XCTAssertTrue(right.contains(layout.arrow))
    XCTAssertEqual(layout.tile.origin, CGPoint(x: 10, y: 10))
    XCTAssertLessThan(layout.tile.maxX, edge.minX + 205)
    XCTAssertNil(PermissionPlacement(settings: edge.offsetBy(dx: 0, dy: -100), visible: right))
    XCTAssertNil(PermissionPlacement(settings: edge.offsetBy(dx: 1060, dy: 0), visible: right))
  }

  func testGuideDoesNotPointAtAnotherPaneOrThroughAnAlert() {
    let bounds = CGRect(x: -850, y: 200, width: 740, height: 640)
    let target = CGRect(x: -850, y: 60, width: 740, height: 640)
    let settings = window(bounds, title: MacPermission.screen.name)
    let badge = CGRect(x: -280, y: 205, width: 66, height: 20)
    XCTAssertEqual(locate([window(bounds, title: "Other window", pid: 93), settings]), target)
    XCTAssertEqual(locate([window(bounds)]), target)
    XCTAssertEqual(locate([window(badge, title: "Status"), settings]), target)
    XCTAssertEqual(locate([window(badge), window(bounds)]), target)
    let french = ["Enregistrement de l’écran"]
    XCTAssertEqual(locate([window(bounds, title: "  Enregistrement de l’écran ")], translated: french), target)
    XCTAssertEqual(locate([window(bounds, title: "Screen Recording")]), target)
    XCTAssertEqual(locate([window(bounds, title: "Accessibility")], permission: .accessibility), target)
    XCTAssertNil(locate([window(bounds, title: "Général")], translated: french))
    XCTAssertNil(locate([window(bounds, title: "General")], translated: french))
    XCTAssertNil(locate([window(bounds, title: MacPermission.accessibility.name)], translated: french))
    XCTAssertEqual(locate([window(bounds, title: " ")], translated: french), target)
    for permission in MacPermission.allCases {
      XCTAssertEqual(locate([window(bounds, title: permission.name.lowercased())], permission: permission), target)
      XCTAssertNil(locate([window(bounds, title: permission.name + " Shortcuts")], permission: permission))
    }
    XCTAssertNil(locate([window(bounds, title: "General"), settings]))
    XCTAssertNil(locate([window(bounds, title: MacPermission.accessibility.name)]))
    XCTAssertNil(locate([window(bounds, title: MacPermission.screen.name, pid: 23)]))
    XCTAssertNil(locate([window(bounds, layer: NSWindow.Level.modalPanel.rawValue), settings]))
    for size in [CGSize(width: 420, height: 165), CGSize(width: 320, height: 640),
                 CGSize(width: 640, height: 450)] {
      let sheet = window(CGRect(origin: CGPoint(x: -800, y: 240), size: size))
      XCTAssertNil(locate([sheet, settings]))
      XCTAssertNil(locate([sheet, window(bounds)], translated: french))
    }
  }

  func testOnlyTheDragTileAcceptsMouseEvents() {
    _ = NSApplication.shared
    let arrow = PermissionDragGuide.panel(interactive: false)
    let tile = PermissionDragGuide.panel(interactive: true)
    defer { arrow.close(); tile.close() }
    XCTAssertTrue(arrow.ignoresMouseEvents)
    XCTAssertFalse(tile.ignoresMouseEvents)
    XCTAssertTrue(arrow.styleMask.contains(.nonactivatingPanel))
    XCTAssertTrue(tile.styleMask.contains(.nonactivatingPanel))
  }

  private func offscreenDisplay() -> CGRect {
    let x = (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 3000
    return CGRect(x: x, y: 0, width: 1512, height: 945)
  }

  @MainActor private final class DragTarget {
    var time = ContinuousClock.now
    var target: PermissionDragGuide.Target?
    var lookups = 0
    var waiting = true
    var windows: [NSDictionary] = []

    func locate(_ permission: MacPermission) -> PermissionDragGuide.Target? {
      lookups += 1
      return target
    }
  }

  func testIdentifiedPaneKeepsGuideOpenAndLossExpiresFromItsLastObservation() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let layout = try XCTUnwrap(PermissionPlacement(
      settings: CGRect(x: display.minX + 320, y: 100, width: 740, height: 730), visible: display))
    let state = DragTarget()
    let start = state.time
    state.target = .init(placement: layout, identified: true)
    let guide = PermissionDragGuide(now: { state.time }, target: state.locate)
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    // Delayed callbacks while the pane is still present must not expire it.
    for seconds in [0, 31, 60, 89, 118] {
      state.time = start + .seconds(seconds)
      timer.fire()
      XCTAssertTrue(timer.isValid)
      try assertNativePanels(guide, at: layout)
    }
    state.target = nil
    state.time = start + .seconds(147)
    timer.fire()
    XCTAssertTrue(timer.isValid)
    XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
    state.target = .init(placement: layout, identified: true)
    timer.fire()
    try assertNativePanels(guide, at: layout)
    state.target = nil
    state.time = start + .seconds(176)
    timer.fire()
    XCTAssertTrue(timer.isValid)
    XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
    state.time = start + .seconds(177)
    timer.fire()
    XCTAssertFalse(timer.isValid)
    XCTAssertNil(guide.tile.contentView)
    XCTAssertNil(guide.arrow.contentView)
    let lookups = state.lookups
    state.target = .init(placement: layout, identified: true)
    timer.fire()
    XCTAssertEqual(state.lookups, lookups)
    XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
  }

  func testAcquisitionStopsAfterThirtySecondsWithoutATarget() throws {
    _ = NSApplication.shared
    let state = DragTarget()
    let start = state.time
    let guide = PermissionDragGuide(now: { state.time }, target: state.locate)
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    state.time = start + .seconds(29)
    timer.fire()
    XCTAssertTrue(timer.isValid)
    let lookups = state.lookups
    state.time = start + .seconds(30)
    timer.fire()
    XCTAssertFalse(timer.isValid)
    XCTAssertEqual(state.lookups, lookups)
    XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
    XCTAssertNil(guide.tile.contentView)
    XCTAssertNil(guide.arrow.contentView)
  }

  func testPreGrantTitlelessWindowIsBoundedAndAnExplicitRequestCanRetry() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let bounds = CGRect(x: display.minX + 320, y: 85, width: 740, height: 730)
    for title in [nil, "  \n "] as [String?] {
      let state = DragTarget()
      let start = state.time
      let pane = try XCTUnwrap(PermissionPlacement.settingsWindow(in: [window(bounds, title: title)],
        pid: 45, primaryTop: 900, titles: PermissionPane.screen.titles))
      XCTAssertFalse(pane.identified)
      let layout = try XCTUnwrap(PermissionPlacement(settings: pane.frame, visible: display))
      state.target = .init(placement: layout, identified: pane.identified)
      let guide = PermissionDragGuide(now: { state.time }, target: state.locate)
      defer { guide.dismiss() }
      var scheduled: Timer?
      guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
      let timer = try XCTUnwrap(scheduled)
      for seconds in [0, 15, 29] {
        state.time = start + .seconds(seconds)
        timer.fire()
        try assertNativePanels(guide, at: layout)
      }
      state.time = start + .seconds(30)
      timer.fire()
      XCTAssertFalse(timer.isValid)
      XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
      XCTAssertNil(guide.tile.contentView)
      XCTAssertNil(guide.arrow.contentView)

      guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
      let retry = try XCTUnwrap(scheduled)
      retry.fire()
      XCTAssertTrue(retry.isValid)
      try assertNativePanels(guide, at: layout)
    }
  }

  func testTitlelessWindowCannotRenewAnIdentifiedPaneOrOutliveTheRequestGrace() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let bounds = CGRect(x: display.minX + 320, y: 85, width: 740, height: 730)
    let state = DragTarget()
    let start = state.time
    state.windows = [window(bounds)]
    let guide = PermissionDragGuide(now: { state.time }, target: { permission in
      PermissionPlacement.settingsWindow(in: state.windows, pid: 45, primaryTop: 900, titles: permission.pane.titles)
        .flatMap { pane in
          PermissionPlacement(settings: pane.frame, visible: display).map {
            .init(placement: $0, identified: pane.identified)
          }
        }
    })
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    timer.fire()
    state.time = start + .seconds(20)
    state.windows = [window(bounds, title: MacPermission.screen.name)]
    timer.fire()
    XCTAssertTrue(guide.tile.isVisible && guide.arrow.isVisible)
    for seconds in [29, 30, 49, 50] {
      state.time = start + .seconds(seconds)
      state.windows = [window(bounds)]
      timer.fire()
      XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
      XCTAssertEqual(timer.isValid, seconds < 50)
    }
  }

  func testNativeDragHidesAChangedOrMissingTargetAndRestoresTheLatestLayoutOnEnd() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let settings = CGRect(x: display.minX + 320, y: 100, width: 740, height: 730)
    let original = try XCTUnwrap(PermissionPlacement(settings: settings, visible: display))
    let moved = try XCTUnwrap(PermissionPlacement(settings: settings.offsetBy(dx: 90, dy: 40), visible: display))
    let state = DragTarget()
    state.target = .init(placement: original, identified: true)
    let guide = PermissionDragGuide(now: { state.time }, target: state.locate)
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    timer.fire()
    let source = try XCTUnwrap(guide.tile.contentView)
    let tile = try XCTUnwrap(source.subviews.first as? NSHostingView<DragTile>).rootView
    tile.dragging(true)
    let arrow = try XCTUnwrap(guide.arrow.contentView)
    for target in [nil, moved, original, moved] as [PermissionPlacement?] {
      state.target = target.map { .init(placement: $0, identified: true) }
      timer.fire()
      XCTAssertTrue(timer.isValid)
      XCTAssertTrue(guide.tile.isVisible)
      XCTAssertTrue(guide.tile.contentView === source)
      XCTAssertEqual(guide.tile.frame, original.tile)
      XCTAssertEqual(guide.arrow.isVisible, target == original)
      XCTAssertTrue(guide.arrow.contentView === arrow)
    }
    tile.dragging(false)
    try assertNativePanels(guide, at: moved)
    XCTAssertTrue(guide.tile.contentView === source)
    let idleArrow = try XCTUnwrap(guide.arrow.contentView?.subviews.first as? NSHostingView<DragArrow>)
    XCTAssertFalse(idleArrow.rootView.dragging)

    tile.dragging(true)
    state.target = nil
    timer.fire()
    XCTAssertTrue(guide.tile.contentView === source)
    XCTAssertFalse(guide.arrow.isVisible)
    tile.dragging(false)
    XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
    XCTAssertNil(guide.tile.contentView)
    XCTAssertNil(guide.arrow.contentView)
    state.target = .init(placement: original, identified: true)
    timer.fire()
    try assertNativePanels(guide, at: original)
    tile.dragging(true)
    tile.close()
    try assertNativePanels(guide, at: original)
  }

  func testLostTargetStopsPollingDuringNativeDragAndRetainsSourceUntilDragEnds() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let layout = try XCTUnwrap(PermissionPlacement(
      settings: CGRect(x: display.minX + 320, y: 100, width: 740, height: 730), visible: display))
    let state = DragTarget()
    let start = state.time
    state.target = .init(placement: layout, identified: true)
    let guide = PermissionDragGuide(now: { state.time }, target: state.locate)
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    timer.fire()
    let source = try XCTUnwrap(guide.tile.contentView)
    let tile = try XCTUnwrap(source.subviews.first as? NSHostingView<DragTile>).rootView
    tile.dragging(true)
    state.target = nil
    state.time = start + .seconds(30)
    timer.fire()
    XCTAssertFalse(timer.isValid)
    XCTAssertFalse(guide.arrow.isVisible)
    XCTAssertTrue(guide.tile.isVisible)
    XCTAssertTrue(guide.tile.contentView === source)
    XCTAssertEqual(guide.tile.frame, layout.tile)
    let lookups = state.lookups
    timer.fire()
    XCTAssertEqual(state.lookups, lookups)
    tile.dragging(false)
    XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
    XCTAssertNil(guide.tile.contentView)
    XCTAssertNil(guide.arrow.contentView)
  }

  func testWhileWaitingCanCloseOrReplaceTheGuideDuringATimerCallback() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let layout = try XCTUnwrap(PermissionPlacement(
      settings: CGRect(x: display.minX + 320, y: 100, width: 740, height: 730), visible: display))
    for replace in [false, true] {
      let guide = PermissionDragGuide { _ in layout }
      defer { guide.dismiss() }
      var scheduled: Timer?
      guide.show(.screen, app: url, schedule: { scheduled = $0 }) { [weak guide] in
        if replace {
          guide?.show(.accessibility, app: self.url, schedule: { scheduled = $0 }) { true }
        } else {
          guide?.dismiss()
        }
        return false
      }
      let original = try XCTUnwrap(scheduled)
      original.fire()
      XCTAssertFalse(original.isValid)
      if replace {
        let replacement = try XCTUnwrap(scheduled)
        XCTAssertTrue(replacement.isValid)
        replacement.fire()
        try assertNativePanels(guide, at: layout)
      } else {
        XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
        XCTAssertNil(guide.tile.contentView)
        XCTAssertNil(guide.arrow.contentView)
      }
    }
  }

  func testWaitingAndCloseCanDismissAnActiveDragWithoutStaleCallbacksReopeningIt() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let layout = try XCTUnwrap(PermissionPlacement(
      settings: CGRect(x: display.minX + 320, y: 100, width: 740, height: 730), visible: display))
    for close in [false, true] {
      let state = DragTarget()
      let guide = PermissionDragGuide { _ in layout }
      defer { guide.dismiss() }
      var scheduled: Timer?
      guide.show(.screen, app: url, schedule: { scheduled = $0 }) { state.waiting }
      let timer = try XCTUnwrap(scheduled)
      timer.fire()
      let tile = try XCTUnwrap(guide.tile.contentView?.subviews.first as? NSHostingView<DragTile>).rootView
      tile.dragging(true)
      if close { tile.close() } else { state.waiting = false; timer.fire() }
      XCTAssertFalse(timer.isValid)
      XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
      XCTAssertNil(guide.tile.contentView)
      XCTAssertNil(guide.arrow.contentView)
      tile.dragging(false)
      tile.dragging(true)
      XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
      XCTAssertNil(guide.tile.contentView)
      XCTAssertNil(guide.arrow.contentView)
    }
  }

  private func assertNativePanels(_ guide: PermissionDragGuide, at layout: PermissionPlacement,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
    XCTAssertTrue(guide.tile.isVisible && guide.arrow.isVisible, file: file, line: line)
    XCTAssertEqual(guide.tile.frame, layout.tile, file: file, line: line)
    XCTAssertEqual(guide.arrow.frame, layout.arrow, file: file, line: line)
    for panel in [guide.tile, guide.arrow] {
      XCTAssertFalse(panel.isKeyWindow || panel.isMainWindow, file: file, line: line)
      XCTAssertFalse(NSScreen.screens.contains { panel.frame.intersects($0.frame) }, file: file, line: line)
      let content = try XCTUnwrap(panel.contentView?.subviews.first, file: file, line: line)
      XCTAssertEqual(content.frame.size, panel.frame.size, file: file, line: line)
    }
    let arrow = try XCTUnwrap(guide.arrow.contentView?.subviews.first as? NSHostingView<DragArrow>,
                             file: file, line: line)
    XCTAssertEqual(arrow.rootView.curve, layout.curve, file: file, line: line)
  }

  func testNativePanelsFollowSettingsResizingAndUseTheSidebarWhenSettingsFillsTheDisplay() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    var settings = CGRect(x: display.minX + 320, y: 100, width: 740, height: 730)
    let guide = PermissionDragGuide { _ in PermissionPlacement(settings: settings, visible: display) }
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    timer.fire()
    let tileContent = try XCTUnwrap(guide.tile.contentView?.subviews.first as? NSHostingView<DragTile>)
    var previousArrow = try XCTUnwrap(guide.arrow.contentView?.subviews.first)

    for next in [settings,
                 CGRect(x: display.minX + 320, y: 100, width: 1000, height: 600),
                 display.insetBy(dx: 10, dy: 10)] {
      let resized = settings != next
      settings = next
      let layout = try XCTUnwrap(PermissionPlacement(settings: settings, visible: display))
      timer.fire()
      try assertNativePanels(guide, at: layout)
      XCTAssertTrue(guide.tile.contentView?.subviews.first === tileContent)
      let arrow = try XCTUnwrap(guide.arrow.contentView?.subviews.first)
      XCTAssertEqual(arrow === previousArrow, !resized)
      timer.fire()
      XCTAssertTrue(guide.arrow.contentView?.subviews.first === arrow)
      previousArrow = arrow
    }
    XCTAssertTrue(settings.contains(guide.tile.frame))
    XCTAssertLessThan(guide.tile.frame.maxX, settings.minX + 205)
  }

  func testNativePanelsDisappearAndRecoverWhenSettingsIsHiddenOrTooSmall() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let settings = CGRect(x: display.minX + 320, y: 100, width: 740, height: 730)
    let layout = try XCTUnwrap(PermissionPlacement(settings: settings, visible: display))
    @MainActor final class Pane {
      var target: CGRect?
    }
    let pane = Pane()
    pane.target = settings
    let guide = PermissionDragGuide { _ in
      pane.target.flatMap { PermissionPlacement(settings: $0, visible: display) }
    }
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    timer.fire()
    try assertNativePanels(guide, at: layout)

    for unavailable in [nil, CGRect(x: settings.minX, y: 100, width: 400, height: 250)] as [CGRect?] {
      let previousTile = try XCTUnwrap(guide.tile.contentView)
      pane.target = unavailable
      timer.fire()
      XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
      XCTAssertNil(guide.tile.contentView)
      XCTAssertNil(guide.arrow.contentView)
      XCTAssertTrue(timer.isValid)
      pane.target = settings
      timer.fire()
      try assertNativePanels(guide, at: layout)
      XCTAssertFalse(guide.tile.contentView === previousTile)
    }
  }

  func testNativePanelsRecoverFromExternalHidingAndDisplacementWithoutRehosting() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    let layout = try XCTUnwrap(PermissionPlacement(
      settings: CGRect(x: display.minX + 320, y: 100, width: 740, height: 730), visible: display))
    let guide = PermissionDragGuide { _ in layout }
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    timer.fire()
    try assertNativePanels(guide, at: layout)
    let tileContent = try XCTUnwrap(guide.tile.contentView)
    let arrowContent = try XCTUnwrap(guide.arrow.contentView)

    for panels in [[guide.tile], [guide.arrow], [guide.tile, guide.arrow]] {
      for panel in panels { panel.orderOut(nil) }
      timer.fire()
      try assertNativePanels(guide, at: layout)
      for panel in panels {
        panel.setFrame(panel.frame.insetBy(dx: 12, dy: 14).offsetBy(dx: 35, dy: 28), display: false)
      }
      timer.fire()
      try assertNativePanels(guide, at: layout)
      for panel in panels {
        panel.orderOut(nil)
        panel.setFrame(panel.frame.offsetBy(dx: 45, dy: 30), display: false)
      }
      timer.fire()
      try assertNativePanels(guide, at: layout)
      XCTAssertTrue(guide.tile.contentView === tileContent)
      XCTAssertTrue(guide.arrow.contentView === arrowContent)
    }
  }

  func testObsoleteDragCallbacksCannotChangeAReopenedGuide() throws {
    _ = NSApplication.shared
    let display = offscreenDisplay()
    var settings = CGRect(x: display.minX + 320, y: 100, width: 740, height: 730)
    let guide = PermissionDragGuide { _ in PermissionPlacement(settings: settings, visible: display) }
    defer { guide.dismiss() }
    var scheduled: Timer?
    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let firstTimer = try XCTUnwrap(scheduled)
    firstTimer.fire()
    let oldTile = try XCTUnwrap(guide.tile.contentView?.subviews.first as? NSHostingView<DragTile>).rootView
    oldTile.dragging(true)
    guide.dismiss()
    XCTAssertFalse(firstTimer.isValid)
    XCTAssertNil(guide.tile.contentView)
    XCTAssertNil(guide.arrow.contentView)

    guide.show(.screen, app: url, schedule: { scheduled = $0 }) { true }
    let timer = try XCTUnwrap(scheduled)
    timer.fire()
    let currentTile = try XCTUnwrap(guide.tile.contentView?.subviews.first as? NSHostingView<DragTile>).rootView
    oldTile.dragging(true)
    settings = settings.offsetBy(dx: 20, dy: 15)
    let currentLayout = try XCTUnwrap(PermissionPlacement(settings: settings, visible: display))
    timer.fire()
    try assertNativePanels(guide, at: currentLayout)

    currentTile.dragging(true)
    let draggingArrow = try XCTUnwrap(guide.arrow.contentView?.subviews.first as? NSHostingView<DragArrow>)
    XCTAssertTrue(draggingArrow.rootView.dragging)
    oldTile.dragging(false)
    oldTile.close()
    settings = settings.offsetBy(dx: 25, dy: 20)
    let nextLayout = try XCTUnwrap(PermissionPlacement(settings: settings, visible: display))
    timer.fire()
    XCTAssertTrue(timer.isValid)
    XCTAssertTrue(guide.tile.isVisible)
    XCTAssertEqual(guide.tile.frame, currentLayout.tile)
    XCTAssertFalse(guide.arrow.isVisible)
    XCTAssertTrue(guide.arrow.contentView?.subviews.first === draggingArrow)
    XCTAssertTrue(draggingArrow.rootView.dragging)

    currentTile.dragging(false)
    let idleArrow = try XCTUnwrap(guide.arrow.contentView?.subviews.first as? NSHostingView<DragArrow>)
    XCTAssertFalse(idleArrow.rootView.dragging)
    timer.fire()
    try assertNativePanels(guide, at: nextLayout)
    currentTile.close()
    XCTAssertFalse(timer.isValid)
    XCTAssertFalse(guide.tile.isVisible || guide.arrow.isVisible)
  }

  func testNativePanelsFollowSettingsAndDisappearOnExitOrGrant() throws {
    _ = NSApplication.shared
    let x = (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 3000
    let display = CGRect(x: x, y: 0, width: 1512, height: 945)
    @MainActor final class Fixture {
      var windows: [NSDictionary] = []
      var waiting = true
    }
    let fixture = Fixture()
    let overlay = PermissionDragGuide { permission in
      XCTAssertEqual(permission, .screen)
      return self.locate(fixture.windows, permission: permission).flatMap {
        PermissionPlacement(settings: $0, visible: display)
      }
    }
    defer { overlay.dismiss() }
    let bounds = CGRect(x: x + 320, y: 85, width: 740, height: 730)
    let settings = window(bounds)
    let frame = try XCTUnwrap(locate([settings]))
    let layout = try XCTUnwrap(PermissionPlacement(settings: frame, visible: display))
    var scheduled: Timer?
    overlay.show(.screen, app: url, schedule: { scheduled = $0 }) { fixture.waiting }
    let timer = try XCTUnwrap(scheduled)
    timer.fire()
    XCTAssertFalse(overlay.tile.isVisible || overlay.arrow.isVisible)
    fixture.windows = [settings]
    timer.fire()
    XCTAssertTrue(overlay.tile.isVisible && overlay.arrow.isVisible)
    XCTAssertEqual(overlay.tile.frame, layout.tile)
    XCTAssertEqual(overlay.arrow.frame, layout.arrow)
    for panel in [overlay.tile, overlay.arrow] {
      XCTAssertFalse(panel.isKeyWindow || panel.isMainWindow)
      XCTAssertFalse(NSScreen.screens.contains { panel.frame.intersects($0.frame) })
      let content = try XCTUnwrap(panel.contentView?.subviews.first)
      XCTAssertEqual(content.frame.size, panel.frame.size)
    }
    fixture.windows = [window(bounds.offsetBy(dx: 74, dy: -35))]
    timer.fire()
    XCTAssertEqual(overlay.tile.frame, layout.tile.offsetBy(dx: 74, dy: 35))
    XCTAssertEqual(overlay.arrow.frame, layout.arrow.offsetBy(dx: 74, dy: 35))

    let sheet = window(bounds.insetBy(dx: 50, dy: 80))
    fixture.windows = [sheet, settings]
    timer.fire()
    XCTAssertFalse(overlay.tile.isVisible || overlay.arrow.isVisible)
    XCTAssertTrue(timer.isValid)
    fixture.windows = [settings]
    timer.fire()
    XCTAssertTrue(overlay.tile.isVisible && overlay.arrow.isVisible)
    XCTAssertEqual(overlay.tile.frame, layout.tile)
    XCTAssertEqual(overlay.arrow.frame, layout.arrow)

    fixture.waiting = false
    timer.fire()
    XCTAssertFalse(timer.isValid)
    XCTAssertFalse(overlay.tile.isVisible || overlay.arrow.isVisible)
    XCTAssertNil(overlay.tile.contentView)
    XCTAssertNil(overlay.arrow.contentView)

    fixture.waiting = true
    overlay.show(.screen, app: url, schedule: { scheduled = $0 }) { fixture.waiting }
    let next = try XCTUnwrap(scheduled)
    next.fire()
    XCTAssertTrue(overlay.tile.isVisible && overlay.arrow.isVisible)
    overlay.dismiss()
    XCTAssertFalse(next.isValid)
    XCTAssertFalse(overlay.tile.isVisible || overlay.arrow.isVisible)
  }
}
