import AppKit
import AutospeakCore
import XCTest
@testable import AutospeakApp

/// Finder, running apps and Applications are replaced with synthetic values.
/// Files exist only in a new temporary folder.
@MainActor final class InstallGuideTests: XCTestCase {
  private let image = URL(filePath: "/Volumes/Autospeak/Autospeak.app")
  private let download = URL(filePath: "/Users/test/Downloads/Autospeak.app")
  private let random = URL(filePath: "/private/var/folders/ab/T/AppTranslocation/0A-1B/d/Autospeak.app")
  private let shared = URL(filePath: "/Applications", directoryHint: .isDirectory)
  private let personal = URL(filePath: "/Users/test/Applications", directoryHint: .isDirectory)
  private let current = AppVersion(short: "0.7.0", build: "14")
  private let older = AppVersion(short: "0.6.0", build: "13")

  private final class Finder {
    var installed = [String: InstalledCopy]()
    var missing = Set<String>()
    var copies = Set<pid_t>()
    var actions = [String]()
    var opens = true
    var quits = 0
  }

  private func guide(_ copy: TemporaryCopy, _ finder: Finder) -> InstallGuide {
    InstallGuide(copy: copy, version: current, folders: [shared, personal], system: .init(
      read: { finder.installed[$0.path] ?? .missing }, exists: { !finder.missing.contains($0.path) },
      otherCopies: { finder.copies }, reveal: { finder.actions.append("reveal " + $0.path) },
      open: { finder.actions.append("open " + $0.path); return finder.opens }), onQuit: { finder.quits += 1 })
  }

  func testOnlyTemporaryAppBundlesNeedInstalling() {
    func detect(_ path: String, readOnly: Bool = false, original: URL? = nil,
                arguments: [String] = []) -> TemporaryCopy? {
      TemporaryCopy.detect(arguments: arguments, bundle: URL(filePath: path),
                           isReadOnly: { $0.path.hasPrefix("/Volumes/") || readOnly }, original: { _ in original })
    }
    for path in ["/Applications/Autospeak.app", "/Users/test/Applications/Autospeak.app", "/Users/test/Tools/Autospeak.app",
                 "/Users/test/autospeak/dist/Autospeak.app", "/Users/test/Downloads/Autospeak.app"] {
      XCTAssertNil(detect(path))
    }
    XCTAssertNil(detect("/Users/test/autospeak/.build/debug", readOnly: true))
    XCTAssertNil(detect("/Users/test/AppTranslocation/Tools/d/Autospeak.app"))
    XCTAssertEqual(detect(random.path, original: URL(fileURLWithPath: "/tmp/other.txt")), .translocated(original: nil))
    XCTAssertEqual(detect(image.path), .diskImage(image))
    XCTAssertEqual(detect(random.path, original: download), .translocated(original: download))
    XCTAssertEqual(detect(random.path, original: image), .diskImage(image))
    XCTAssertEqual(detect(random.path), .translocated(original: nil))
    XCTAssertEqual(detect(random.path, original: random), .translocated(original: nil))
    // Settings and permission launches must not bypass this step. Simulations do.
    for arguments in [["--settings"], ["--request-permissions"]] {
      XCTAssertEqual(detect(image.path, arguments: arguments), .diskImage(image))
    }
    for arguments in [["--simulate-live"], ["--simulate-live", "--settings"], ["--simulate-render", "/tmp/x"]] {
      XCTAssertNil(detect(image.path, arguments: arguments))
      XCTAssertNil(detect(random.path, arguments: arguments))
    }
    XCTAssertFalse(TemporaryCopy.onReadOnlyDisk(shared))
    XCTAssertFalse(TemporaryCopy.onReadOnlyDisk(FileManager.default.temporaryDirectory))
    XCTAssertNil(TemporaryCopy.detect())
  }

  func testInstallingFromTheDiskImage() {
    let finder = Finder()
    let setup = guide(.diskImage(image), finder)
    XCTAssertEqual(setup.status, .install)
    XCTAssertTrue(finder.actions.isEmpty)
    setup.showInFinder()
    XCTAssertEqual(finder.actions, ["open /Applications", "reveal " + image.path])
    // A copy in progress must not be reported as damaged.
    finder.installed["/Applications/Autospeak.app"] = .unrecognized
    for _ in 0..<5 { setup.refresh() }
    XCTAssertEqual(setup.status, .install)
    finder.installed["/Applications/Autospeak.app"] = .app(current)
    setup.refresh()
    XCTAssertEqual(setup.status, .installed)
    XCTAssertFalse(setup.otherCopyOpen)
    finder.actions = []
    setup.showInFinder()
    XCTAssertEqual(finder.actions, ["reveal /Applications/Autospeak.app"])
    XCTAssertEqual(finder.quits, 0)
    finder.copies = [42]
    setup.refresh()
    setup.refresh()
    setup.quit()
    setup.showInFinder()
    XCTAssertEqual(finder.quits, 1)
    XCTAssertEqual(finder.actions.count, 1)
  }

  func testExistingInstallations() {
    for (build, result) in [("9", InstallGuide.Status.update(.init(short: "0.5.0", build: "9"))),
                            (current.build, .installed), ("100", .installed)] {
      let finder = Finder()
      finder.installed["/Applications/Autospeak.app"] = .app(.init(short: "0.5.0", build: build))
      XCTAssertEqual(guide(.diskImage(image), finder).status, result)
    }
    let finder = Finder()
    finder.copies = [7]
    finder.installed["/Applications/Autospeak.app"] = .app(older)
    let update = guide(.diskImage(image), finder)
    XCTAssertTrue(update.otherCopyOpen)
    XCTAssertEqual(finder.quits, 0)
    finder.copies = []
    update.refresh()
    XCTAssertFalse(update.otherCopyOpen)
    finder.installed["/Applications/Autospeak.app"] = .missing
    update.refresh()
    XCTAssertEqual(update.status, .install)
    finder.installed["/Applications/Autospeak.app"] = .app(current)
    update.refresh()
    XCTAssertEqual(update.status, .installed)
    finder.copies = [8]
    update.refresh()
    XCTAssertEqual(finder.quits, 1)

    // A current personal copy wins over an old shared copy.
    let both = Finder()
    both.installed["/Applications/Autospeak.app"] = .app(older)
    both.installed["/Users/test/Applications/Autospeak.app"] = .app(current)
    let account = guide(.diskImage(image), both)
    XCTAssertEqual(account.status, .installed)
    XCTAssertEqual(account.destination.path, "/Users/test/Applications/Autospeak.app")

    let taken = Finder()
    taken.installed["/Applications/Autospeak.app"] = .unrecognized
    let other = guide(.diskImage(image), taken)
    XCTAssertEqual(other.status, .nameTaken)
    other.showInFinder()
    XCTAssertEqual(taken.actions, ["reveal /Applications/Autospeak.app"])
    taken.installed = [:]
    other.refresh()
    XCTAssertEqual(other.status, .install)
    taken.installed["/Applications/Autospeak.app"] = .unrecognized
    for _ in 0..<6 { other.refresh() }
    XCTAssertEqual(other.status, .nameTaken)
  }

  func testTranslocatedDownloads() {
    let finder = Finder()
    let setup = guide(.translocated(original: download), finder)
    setup.showInFinder()
    XCTAssertEqual(finder.actions, ["open /Applications", "reveal " + download.path])
    finder.missing = [download.path]
    setup.refresh()
    XCTAssertEqual(setup.status, .movedElsewhere)
    finder.installed["/Applications/Autospeak.app"] = .app(current)
    setup.refresh()
    XCTAssertEqual(setup.status, .installed)

    let unknown = Finder()
    unknown.opens = false
    let lost = guide(.translocated(original: nil), unknown)
    lost.showInFinder()
    XCTAssertEqual(unknown.actions, ["open /Applications"])
    XCTAssertTrue(lost.openFailed)
    unknown.opens = true
    lost.showInFinder()
    XCTAssertFalse(lost.openFailed)

    // Extracted or copied straight into Applications without Finder.
    let inPlace = Finder()
    let path = "/Applications/Autospeak.app"
    inPlace.installed[path] = .app(current)
    let isolated = guide(.translocated(original: URL(filePath: path, directoryHint: .isDirectory)), inPlace)
    XCTAssertEqual(isolated.status, .moveOutAndBack)
    inPlace.missing = [path]
    isolated.refresh()
    XCTAssertEqual(isolated.status, .moveBack)
    inPlace.missing = []
    isolated.refresh()
    XCTAssertEqual(isolated.status, .installed)
    XCTAssertEqual(inPlace.quits, 0)
  }

  func testMovingAnIsolatedAppBackRequiresACompleteCurrentCopy() {
    let path = "/Applications/Autospeak.app"
    for source in [URL(filePath: path), nil] {
      let finder = Finder()
      finder.installed[path] = .app(current)
      let setup = guide(.translocated(original: source), finder)
      XCTAssertEqual(setup.status, .moveOutAndBack)
      setup.showInFinder()
      XCTAssertEqual(finder.actions, ["reveal " + path])
      finder.installed[path] = .missing
      finder.missing = [path]
      setup.refresh()
      XCTAssertEqual(setup.status, .moveBack)
      finder.missing = []
      finder.installed[path] = .unrecognized
      for _ in 0..<6 { setup.refresh() }
      XCTAssertEqual(setup.status, .nameTaken)
      finder.installed[path] = .app(older)
      setup.refresh()
      XCTAssertNotEqual(setup.status, .installed)
      finder.installed[path] = .app(current)
      setup.refresh()
      XCTAssertEqual(setup.status, .installed)
    }
  }

  func testUnknownSourceLeavesIndependentInstallationsAlone() {
    let path = "/Users/test/Applications/Autospeak.app"
    for state in ["newer", "running", "just copied"] {
      let finder = Finder()
      if state == "running" { finder.copies = [42] }
      if state != "just copied" {
        finder.installed[path] = .app(state == "newer" ? .init(short: "0.8", build: "15") : current)
      }
      let setup = guide(.translocated(original: nil), finder)
      if state == "just copied" {
        XCTAssertEqual(setup.status, .install)
        finder.installed[path] = .app(current)
        setup.refresh()
      }
      XCTAssertEqual(setup.status, .installed, state)
      XCTAssertEqual(setup.folder, personal)
    }
  }

  func testReadsReplacedAndDamagedAppsFromDisk() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(path: "install-test-" + UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let app = root.appending(path: "Autospeak.app", directoryHint: .isDirectory)
    let macOS = app.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
    func read() -> InstalledCopy { .read(app, identifier: InstallGuide.identifier) }
    func write(_ id: String, _ version: AppVersion, executable: String = "AutospeakApp") throws {
      let info = ["CFBundleIdentifier": id, "CFBundleExecutable": executable,
                  "CFBundleShortVersionString": version.short, "CFBundleVersion": version.build]
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: app.appending(path: "Contents/Info.plist"))
    }
    XCTAssertEqual(read(), .missing)
    try files.createDirectory(at: macOS, withIntermediateDirectories: true)
    XCTAssertEqual(read(), .unrecognized)
    try write(InstallGuide.identifier, older)
    XCTAssertEqual(read(), .unrecognized)
    XCTAssertTrue(files.createFile(atPath: macOS.appending(path: "AutospeakApp").path, contents: Data(),
                                   attributes: [.posixPermissions: 0o755]))
    XCTAssertEqual(read(), .app(older))
    try write(InstallGuide.identifier, current)
    XCTAssertEqual(read(), .app(current))
    try write(InstallGuide.identifier, current, executable: "../MacOS/AutospeakApp")
    XCTAssertEqual(read(), .unrecognized)
    try write(InstallGuide.identifier, .init(short: "0.7.0", build: "other\ntext"))
    XCTAssertEqual(read(), .unrecognized)
    try write("com.example.other", current)
    XCTAssertEqual(read(), .unrecognized)
    try files.removeItem(at: app)
    try files.createSymbolicLink(at: app, withDestinationURL: root.appending(path: "gone"))
    XCTAssertEqual(read(), .unrecognized)
  }

  /// Render every state offscreen, at both window sizes.
  func testInstallWindows() async throws {
    guard let path = ProcessInfo.processInfo.environment["AUTOSPEAK_INTERFACE_PREVIEWS"] else { return }
    let directory = URL(filePath: path, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    _ = NSApplication.shared
    func render(_ name: String, _ copy: TemporaryCopy, dark: Bool = false, compact: Bool = false,
                _ prepare: (Finder) -> Void = { _ in }) async throws {
      let finder = Finder()
      prepare(finder)
      let window = InstallView.window(guide(copy, finder))
      defer { window.close() }
      XCTAssertEqual(window.contentMinSize, SetupWindow.minimum)
      if compact { window.setContentSize(SetupWindow.minimum) }
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      window.setFrameOrigin(CGPoint(x: (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 3000, y: 0))
      XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
      window.orderFrontRegardless()
      try await Task.sleep(for: .milliseconds(215))
      window.displayIfNeeded()
      let view = try XCTUnwrap(window.contentView)
      let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
      view.cacheDisplay(in: view.bounds, to: rep)
      let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
      XCTAssertGreaterThan(png.count, 5000, name)
      try png.write(to: directory.appending(path: name + ".png"), options: .atomic)
      XCTAssertTrue(finder.actions.isEmpty)
      XCTAssertEqual(finder.quits, 0)
    }
    let app = "/Applications/Autospeak.app"
    try await render("install-image", .diskImage(image))
    try await render("install-download", .translocated(original: download), dark: true)
    try await render("install-unknown", .translocated(original: nil))
    try await render("install-update", .diskImage(image), dark: true) { $0.installed[app] = .app(self.older) }
    try await render("install-update-open", .diskImage(image), dark: true, compact: true) {
      $0.installed[app] = .app(self.older)
      $0.copies = [7]
    }
    try await render("install-name-taken", .diskImage(image)) { $0.installed[app] = .unrecognized }
    try await render("install-in-place", .translocated(original: URL(filePath: app)), compact: true) {
      $0.installed[app] = .app(self.current)
    }
    try await render("install-isolated", .translocated(original: nil), dark: true) {
      $0.installed[app] = .app(self.current)
    }
    try await render("install-done", .diskImage(image)) { $0.installed[app] = .app(self.current) }
    try await render("install-open", .diskImage(image), dark: true) {
      $0.installed[app] = .app(self.current)
      $0.copies = [7]
    }
    try await render("install-moved", .translocated(original: download)) { $0.missing = [self.download.path] }
  }
}
