import AppKit
import AutospeakCore
import XCTest
@testable import AutospeakApp

@MainActor final class PermissionGuideTests: XCTestCase {
  private let url = URL(filePath: "/Users/Test User/Applications/Autospeak.app", directoryHint: .isDirectory)
  private let both = SystemAccess(accessibility: true, recording: true)
  private let neither = SystemAccess(accessibility: false, recording: false)

  private func session(_ access: SystemAccess) -> SettingsSession {
    SettingsSession(config: .init(isEnabled: false), page: .setup, access: access, local: .ready, models: [])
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

  func testSettingsGeometryUsesTheUpperListOnEachDisplay() throws {
    for screen in [CGRect(x: 0, y: 50, width: 1440, height: 850),
                   CGRect(x: -1680, y: 240, width: 1680, height: 990),
                   CGRect(x: 100, y: -720, width: 1024, height: 680)] {
      for offset in [0, (screen.width - 740) / 2, screen.width - 740] {
        let settings = CGRect(x: screen.minX + offset, y: screen.minY + 20, width: 740, height: screen.height - 40)
        let layout = try XCTUnwrap(PermissionPlacement(settings: settings, visible: screen))
        XCTAssertTrue(screen.contains(layout.tile))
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

  func testGuideDoesNotPointAtAnotherPaneOrThroughAnAlert() throws {
    func row(_ pid: Int, _ name: String?, _ width: Int = 740, _ height: Int = 640) -> NSDictionary {
      let row: NSMutableDictionary = [
        kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: 0,
        kCGWindowBounds as String: CGRect(x: -850, y: 200, width: width, height: height).dictionaryRepresentation
      ]
      if let name { row[kCGWindowName as String] = name }
      return row
    }
    func locate(_ windows: [NSDictionary]) -> CGRect? {
      PermissionPlacement.settingsFrame(in: windows, pid: 45, primaryTop: 900, permission: .screen, english: true)
    }
    let settings = row(45, MacPermission.screen.name)
    XCTAssertEqual(locate([row(93, "Other window"), settings]), CGRect(x: -850, y: 60, width: 740, height: 640))
    XCTAssertEqual(locate([row(45, nil)]), locate([settings]))
    XCTAssertEqual(locate([row(45, "Status", 66, 20), settings]), locate([settings]))
    XCTAssertEqual(locate([row(45, nil, 66, 20), row(45, nil)]), locate([settings]))
    XCTAssertNil(locate([row(45, nil, 420, 165), settings]))
    XCTAssertNil(locate([row(45, nil, 320), settings]))
    XCTAssertNil(locate([row(45, "General")]))
    XCTAssertNil(locate([row(45, MacPermission.accessibility.name)]))
    XCTAssertNil(locate([row(23, MacPermission.screen.name)]))
    let arrow = PermissionDragGuide.panel(interactive: false)
    let tile = PermissionDragGuide.panel(interactive: true)
    defer { arrow.close(); tile.close() }
    XCTAssertTrue(arrow.ignoresMouseEvents)
    XCTAssertFalse(tile.ignoresMouseEvents)
    XCTAssertTrue(arrow.styleMask.contains(.nonactivatingPanel))
    XCTAssertTrue(tile.styleMask.contains(.nonactivatingPanel))
  }

  func testNativePanelsFollowSettingsAndDisappearOnExitOrGrant() async throws {
    _ = NSApplication.shared
    let x = (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 3000
    let display = CGRect(x: x, y: 0, width: 1512, height: 945)
    @MainActor final class Fixture {
      var window: CGRect?
      var waiting = true
    }
    let fixture = Fixture()
    let overlay = PermissionDragGuide { permission in
      XCTAssertEqual(permission, .screen)
      return fixture.window.flatMap { PermissionPlacement(settings: $0, visible: display) }
    }
    defer { overlay.dismiss() }
    func expect(_ condition: () -> Bool) async throws {
      for _ in 0..<90 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(20))
      }
      XCTAssertTrue(condition())
    }
    let frame = CGRect(x: x + 320, y: 85, width: 740, height: 730)
    let layout = try XCTUnwrap(PermissionPlacement(settings: frame, visible: display))
    overlay.show(.screen, app: url) { fixture.waiting }
    XCTAssertFalse(overlay.tile.isVisible || overlay.arrow.isVisible)
    fixture.window = frame
    try await expect { overlay.tile.isVisible && overlay.arrow.isVisible }
    XCTAssertEqual(overlay.tile.frame, layout.tile)
    XCTAssertEqual(overlay.arrow.frame, layout.arrow)
    for panel in [overlay.tile, overlay.arrow] {
      XCTAssertFalse(panel.isKeyWindow || panel.isMainWindow)
      XCTAssertFalse(NSScreen.screens.contains { panel.frame.intersects($0.frame) })
      let content = try XCTUnwrap(panel.contentView?.subviews.first)
      XCTAssertEqual(content.frame.size, panel.frame.size)
    }
    fixture.window = frame.offsetBy(dx: 74, dy: 35)
    try await expect { overlay.tile.frame == layout.tile.offsetBy(dx: 74, dy: 35) }
    XCTAssertEqual(overlay.arrow.frame, layout.arrow.offsetBy(dx: 74, dy: 35))
    fixture.window = nil
    try await expect { !overlay.tile.isVisible && !overlay.arrow.isVisible }
    fixture.window = frame
    overlay.show(.screen, app: url) { fixture.waiting }
    try await expect { overlay.tile.isVisible && overlay.arrow.isVisible }
    fixture.waiting = false
    try await expect { !overlay.tile.isVisible && !overlay.arrow.isVisible }
    XCTAssertNil(overlay.tile.contentView)
    XCTAssertNil(overlay.arrow.contentView)
  }
}
