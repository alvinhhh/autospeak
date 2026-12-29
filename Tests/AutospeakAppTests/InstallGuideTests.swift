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
  private let shipped = AppVersion(short: "0.7.1", build: "16")

  private func packageVersion() throws -> AppVersion {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    let data = try Data(contentsOf: root.appending(path: "scripts/packaging/Info.plist"))
    let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    return try AppVersion(short: XCTUnwrap(info["CFBundleShortVersionString"] as? String),
                          build: XCTUnwrap(info["CFBundleVersion"] as? String))
  }

  private final class Finder {
    var installed = [String: InstalledCopy]()
    var missing = Set<String>()
    var unwritable = Set<String>()
    var copies = Set<pid_t>()
    var locations = [pid_t: String]()
    var fileIDs = [String: UInt64]()
    var actions = [String]()
    var opens = true
    var quits = 0
  }

  private func guide(_ copy: TemporaryCopy, _ finder: Finder, version: AppVersion? = nil) -> InstallGuide {
    InstallGuide(copy: copy, version: version ?? current, folders: [shared, personal], system: .init(
      read: { finder.installed[$0.path] ?? .missing }, exists: { !finder.missing.contains($0.path) },
      canInstall: { !finder.unwritable.contains($0.path) }, otherCopies: { finder.copies },
      location: { pid in
        let path = finder.locations[pid] ?? "/Applications/Autospeak.app"
        return path.isEmpty ? nil : path
      },
      executableID: { finder.fileIDs[$0.path] ?? 1 },
      reveal: { finder.actions.append("reveal " + $0.path) },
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

  func testPackagedUpdateFromPublishedRelease() throws {
    let candidate = try packageVersion()
    XCTAssertTrue(shipped.isOlder(than: candidate))
    for source in [TemporaryCopy.diskImage(image), .translocated(original: download), .translocated(original: nil)] {
      let finder = Finder()
      let path = shared.appendingPathComponent("Autospeak.app").path
      finder.installed[path] = .app(shipped)
      let update = guide(source, finder, version: candidate)
      XCTAssertEqual(update.status, .update(shipped))
      finder.installed[path] = .incomplete(candidate)
      update.refresh()
      XCTAssertEqual(update.status, .incomplete)
      XCTAssertEqual(guide(source, finder, version: shipped).status, .newerCopy)
      finder.installed[path] = .app(candidate)
      update.refresh()
      XCTAssertEqual(update.status, .installed)
      XCTAssertEqual(guide(source, finder, version: shipped).status, .installed)
      XCTAssertTrue(finder.actions.isEmpty)
    }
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

  func testCancelledAndPartialCopiesDoNotKeepTheInstalledState() {
    let finder = Finder()
    let path = shared.appendingPathComponent("Autospeak.app").path
    let setup = guide(.diskImage(image), finder)
    finder.installed[path] = .unrecognized
    for _ in 0..<6 { setup.refresh() }
    XCTAssertEqual(setup.status, .nameTaken)
    finder.installed[path] = .missing
    setup.refresh()
    XCTAssertEqual(setup.status, .install)
    finder.installed[path] = .app(current)
    setup.refresh()
    XCTAssertEqual(setup.status, .installed)

    finder.installed[path] = .unrecognized
    setup.refresh()
    XCTAssertEqual(setup.status, .install)
    for _ in 0..<5 { setup.refresh() }
    XCTAssertEqual(setup.status, .nameTaken)
    finder.installed[path] = .missing
    setup.refresh()
    XCTAssertEqual(setup.status, .install)
    XCTAssertEqual(finder.quits, 0)
  }

  func testHandoffRequiresANewProcessAtACompleteCurrentDestination() {
    let path = shared.appendingPathComponent("Autospeak.app").path
    let finder = Finder()
    finder.installed[path] = .app(older)
    let setup = guide(.diskImage(image), finder)
    finder.copies = [7]
    setup.refresh()
    XCTAssertEqual(setup.status, .update(older))
    XCTAssertTrue(setup.otherCopyOpen)
    XCTAssertEqual(finder.quits, 0)

    // Replacing the disk files does not replace the older process in memory.
    finder.installed[path] = .app(current)
    setup.refresh()
    XCTAssertEqual(setup.status, .installed)
    XCTAssertTrue(setup.otherCopyOpen)
    XCTAssertFalse(setup.installedCopyOpen)
    XCTAssertEqual(finder.quits, 0)

    // A process launched from a different location is not the installed app.
    finder.copies = [7, 8]
    finder.locations[8] = image.path
    setup.refresh()
    XCTAssertEqual(finder.quits, 0)
    XCTAssertTrue(setup.otherCopyOpen)
    XCTAssertFalse(setup.installedCopyOpen)
    finder.copies = [8]
    setup.refresh()
    finder.copies = [8, 9]
    finder.locations[9] = path
    setup.refresh()
    setup.refresh()
    XCTAssertEqual(finder.quits, 1)
  }

  func testIncompleteCopyCannotHandOffUntilItIsComplete() {
    let path = shared.appendingPathComponent("Autospeak.app").path
    let finder = Finder()
    finder.installed[path] = .incomplete(shipped)
    let setup = guide(.diskImage(image), finder, version: shipped)
    XCTAssertEqual(setup.status, .incomplete)
    finder.copies = [42]
    for _ in 0..<6 { setup.refresh() }
    XCTAssertEqual(setup.status, .incomplete)
    XCTAssertFalse(setup.installedCopyOpen)
    XCTAssertEqual(finder.quits, 0)

    finder.installed[path] = .app(older)
    setup.refresh()
    XCTAssertEqual(setup.status, .update(older))
    finder.installed[path] = .incomplete(shipped)
    setup.refresh()
    XCTAssertEqual(setup.status, .incomplete)
    finder.installed[path] = .app(shipped)
    setup.refresh()
    XCTAssertEqual(setup.status, .installed)
    XCTAssertFalse(setup.installedCopyOpen)
    XCTAssertEqual(finder.quits, 0)
    finder.copies.insert(43)
    setup.refresh()
    XCTAssertEqual(finder.quits, 1)
  }

  func testAnOlderInstallerDoesNotOfferToReplaceANewerUnverifiedCopy() {
    let newer = AppVersion(short: "0.7.1", build: "17")
    for folder in [shared, personal] {
      let app = folder.appendingPathComponent("Autospeak.app")
      for source in [TemporaryCopy.diskImage(image), .translocated(original: app)] {
        let finder = Finder()
        if folder == personal { finder.unwritable.insert(shared.path) }
        finder.installed[app.path] = .incomplete(newer)
        let setup = guide(source, finder, version: shipped)
        XCTAssertEqual(setup.status, .newerCopy)
        XCTAssertEqual(setup.destination.path, app.path)
        setup.showInFinder()
        XCTAssertEqual(finder.actions, ["reveal " + app.path])
        finder.installed[app.path] = .app(newer)
        setup.refresh()
        XCTAssertEqual(setup.status, .installed)
        XCTAssertEqual(finder.quits, 0)
      }
    }
  }

  func testAnUnrelatedRunningCopyDoesNotMakeTheInstalledCopyOpen() {
    let finder = Finder()
    finder.installed[personal.appendingPathComponent("Autospeak.app").path] = .app(current)
    finder.copies = [7]
    finder.locations[7] = shared.appendingPathComponent("Autospeak.app").path
    let setup = guide(.diskImage(image), finder)
    XCTAssertEqual(setup.status, .installed)
    XCTAssertEqual(setup.folder, personal)
    XCTAssertTrue(setup.otherCopyOpen)
    XCTAssertFalse(setup.installedCopyOpen)
    XCTAssertEqual(finder.quits, 0)
  }

  func testLaunchCanReportItsLocationAfterThePIDAppears() {
    let path = shared.appendingPathComponent("Autospeak.app").path
    let finder = Finder()
    finder.installed[path] = .app(current)
    let setup = guide(.diskImage(image), finder)
    finder.copies = [42]
    finder.locations[42] = ""
    setup.refresh()
    XCTAssertEqual(finder.quits, 0)
    finder.locations[42] = path
    setup.refresh()
    setup.refresh()
    XCTAssertEqual(finder.quits, 1)
  }

  func testExistingProcessesCanResolveIndependentlyAfterLaunch() {
    let path = personal.appendingPathComponent("Autospeak.app").path
    let finder = Finder()
    finder.installed[path] = .app(current)
    finder.copies = [7, 8]
    finder.locations = [7: "", 8: ""]
    let setup = guide(.diskImage(image), finder)
    XCTAssertFalse(setup.installedCopyOpen)
    finder.locations[7] = image.path
    setup.refresh()
    XCTAssertFalse(setup.installedCopyOpen)
    finder.locations[8] = path
    setup.refresh()
    XCTAssertTrue(setup.installedCopyOpen)
    XCTAssertEqual(finder.quits, 0)
    finder.copies = [7]
    setup.refresh()
    XCTAssertTrue(setup.otherCopyOpen)
    XCTAssertFalse(setup.installedCopyOpen)
    // A PID observed to exit can be reused for a new launch.
    finder.copies.insert(8)
    setup.refresh()
    XCTAssertEqual(finder.quits, 1)
  }

  func testLateLocationsCannotClaimAReplacementAtTheSamePath() {
    let path = shared.appendingPathComponent("Autospeak.app").path
    for initial in [InstalledCopy.missing, .app(older), .app(current), .unrecognized] {
      let finder = Finder()
      finder.installed[path] = initial
      finder.copies = [7]
      finder.locations = [7: "", 8: ""]
      let setup = guide(.diskImage(image), finder)
      finder.copies.insert(8)
      setup.refresh()
      finder.installed[path] = .app(current)
      if initial == .app(current) { finder.fileIDs[path] = 2 }
      finder.locations = [7: path, 8: path]
      setup.refresh()
      XCTAssertEqual(setup.status, .installed)
      XCTAssertFalse(setup.installedCopyOpen)
      XCTAssertTrue(setup.otherCopyOpen)
      XCTAssertEqual(finder.quits, 0)
      finder.copies.insert(9)
      setup.refresh()
      XCTAssertEqual(finder.quits, 1)
    }
  }

  func testReplacingOneOfTwoInstallationsPreservesTheOtherRunningCopy() {
    let first = shared.appendingPathComponent("Autospeak.app").path
    let second = personal.appendingPathComponent("Autospeak.app").path
    let finder = Finder()
    finder.installed = [first: .app(current), second: .app(current)]
    finder.copies = [7, 8]
    finder.locations = [7: first, 8: ""]
    let setup = guide(.diskImage(image), finder)
    XCTAssertTrue(setup.installedCopyOpen)
    finder.installed[first] = .unrecognized
    finder.locations[8] = second
    setup.refresh()
    XCTAssertEqual(setup.folder, personal)
    XCTAssertTrue(setup.installedCopyOpen)
    finder.installed[first] = .app(current)
    setup.refresh()
    XCTAssertEqual(setup.folder, shared)
    XCTAssertFalse(setup.installedCopyOpen)
    XCTAssertEqual(finder.quits, 0)
  }

  func testAnAlreadyOpenInstalledCopyCanFinishTheGuide() {
    let finder = Finder()
    finder.installed[shared.appendingPathComponent("Autospeak.app").path] = .app(current)
    finder.copies = [7]
    let setup = guide(.diskImage(image), finder)
    XCTAssertEqual(setup.status, .installed)
    XCTAssertTrue(setup.otherCopyOpen)
    XCTAssertTrue(setup.installedCopyOpen)
    XCTAssertEqual(finder.quits, 0)
    setup.quit()
    setup.quit()
    XCTAssertEqual(finder.quits, 1)
  }

  func testNonAdminInstallUsesThePersonalApplicationsFolder() {
    let path = personal.appendingPathComponent("Autospeak.app").path
    for sharedCopy in [InstalledCopy.missing, .app(older), .unrecognized] {
      let finder = Finder()
      finder.unwritable = [shared.path]
      finder.installed[shared.appendingPathComponent("Autospeak.app").path] = sharedCopy
      let setup = guide(.diskImage(image), finder)
      XCTAssertEqual(setup.status, .install)
      XCTAssertEqual(setup.folder, personal)
      setup.showInFinder()
      XCTAssertEqual(finder.actions, ["open " + personal.path, "reveal " + image.path])
      finder.installed[path] = .app(current)
      setup.refresh()
      XCTAssertEqual(setup.status, .installed)
      finder.copies = [42]
      finder.locations[42] = path
      setup.refresh()
      XCTAssertEqual(finder.quits, 1)
    }
  }

  func testMissingPersonalApplicationsFolderOpensItsParent() {
    let finder = Finder()
    finder.unwritable = [shared.path]
    finder.missing = [personal.path]
    let setup = guide(.diskImage(image), finder)
    XCTAssertEqual(setup.status, .install)
    XCTAssertEqual(setup.folder, personal)
    XCTAssertTrue(setup.folderNeedsCreation)
    setup.showInFinder()
    XCTAssertEqual(finder.actions, ["open " + personal.deletingLastPathComponent().path, "reveal " + image.path])
    finder.missing = []
    setup.refresh()
    XCTAssertFalse(setup.folderNeedsCreation)
    finder.actions = []
    setup.showInFinder()
    XCTAssertEqual(finder.actions, ["open " + personal.path, "reveal " + image.path])
  }

  func testAnExistingCurrentSharedCopyStillWinsWhenItsFolderIsNotWritable() {
    let finder = Finder()
    finder.unwritable = [shared.path]
    finder.installed[shared.appendingPathComponent("Autospeak.app").path] = .app(current)
    let setup = guide(.diskImage(image), finder)
    XCTAssertEqual(setup.status, .installed)
    XCTAssertEqual(setup.folder, shared)
    XCTAssertFalse(setup.folderNeedsCreation)
  }

  func testNonAdminUpdateAndConflictingPersonalDestination() {
    let finder = Finder()
    let path = personal.appendingPathComponent("Autospeak.app").path
    finder.unwritable = [shared.path]
    finder.installed[path] = .app(older)
    finder.copies = [7]
    finder.locations[7] = path
    let setup = guide(.diskImage(image), finder)
    XCTAssertEqual(setup.folder, personal)
    XCTAssertEqual(setup.status, .update(older))
    XCTAssertTrue(setup.otherCopyOpen)
    finder.installed[path] = .unrecognized
    finder.copies = []
    setup.refresh()
    XCTAssertFalse(setup.otherCopyOpen)
    for _ in 0..<5 { setup.refresh() }
    XCTAssertEqual(setup.status, .nameTaken)
    setup.showInFinder()
    XCTAssertEqual(finder.actions, ["reveal " + path])
    XCTAssertEqual(finder.quits, 0)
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

  // Synthetic 64-bit Mach-O with __text, __LINKEDIT and LC_MAIN or LC_ID_DYLIB.
  // Fields are written independently of the reader's imported Mach-O structs.
  private func thinExecutable(intel: Bool = false, signature: Bool = false, dylib: Bool = false) -> Data {
    var data = Data()
    func words(_ values: UInt32...) {
      for word in values { withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) } }
    }
    func name(_ value: String) {
      data.append(contentsOf: value.utf8)
      data.append(Data(count: 16 - value.utf8.count))
    }
    let identifier = "@rpath/llama.framework/Versions/Current/llama"
    let finalCommandSize = dylib ? (24 + identifier.utf8.count + 1 + 7) / 8 * 8 : 24
    words(0xfeedfacf, intel ? 0x01000007 : 0x0100000c, intel ? 3 : 0, dylib ? 6 : 2,
          signature ? 4 : 3, UInt32(224 + finalCommandSize + (signature ? 16 : 0)), dylib ? 0x100085 : 0x200085, 0)
    words(0x19, 152)
    name("__TEXT")
    words(0, 1, 0x4000, 0, 0, 0, 0x4000, 0, 5, 5, 1, 0)
    name("__text")
    name("__TEXT")
    words(0x1000, 1, 4, 0, 0x1000, 2, 0, 0, 0x80000400, 0, 0, 0)
    words(0x19, 72)
    name("__LINKEDIT")
    words(0x4000, 1, 0x4000, 0, 0x4000, 0, 0x400, 0, 1, 1, 0, 0)
    if dylib {
      words(0xd, UInt32(finalCommandSize), 24, 0, 0x10000, 0x10000)
      data.append(contentsOf: identifier.utf8)
      data.append(Data(count: finalCommandSize - 24 - identifier.utf8.count))
    } else {
      words(0x80000028, 24, 0x1000, 0, 0, 0)
    }
    if signature { words(0x1d, 16, 0x4200, 0x200) }
    data.append(Data(count: 0x1000 - data.count))
    words(intel ? 0x909090c3 : 0xd65f03c0)
    data.append(Data(count: 0x4400 - data.count))
    if signature {
      // An embedded signature container, without real credentials or signing.
      data.replaceSubrange(0x4200..<0x4208, with: [0xfa, 0xde, 0x0c, 0xc0, 0, 0, 2, 0])
    }
    return data
  }

  private func universalExecutable(wide: Bool, dylib: Bool = false) -> Data {
    var data = Data()
    func words(_ values: UInt32...) {
      for word in values { withUnsafeBytes(of: word.bigEndian) { data.append(contentsOf: $0) } }
    }
    words(wide ? 0xcafebabf : 0xcafebabe, 2)
    let slices: [(UInt32, UInt32, UInt32)] = [(0x01000007, 3, 0x4000), (0x0100000c, 0, 0xc000)]
    for (cpu, subtype, offset) in slices {
      words(cpu, subtype)
      if wide { words(0, offset, 0, 0x4400, 14, 0) }
      else { words(offset, 0x4400, 14) }
    }
    data.append(Data(count: 0x4000 - data.count))
    data.append(thinExecutable(intel: true, dylib: dylib))
    data.append(Data(count: 0xc000 - data.count))
    data.append(thinExecutable(signature: true, dylib: dylib))
    return data
  }

  private func packagedApp(at app: URL, executable: Data, library: Data) throws {
    let files = FileManager.default
    let runtime = "Contents/Frameworks/llama.framework"
    for path in ["Contents/MacOS", "Contents/Resources/Licenses", "Contents/_CodeSignature",
                 runtime + "/Versions/A/Resources", runtime + "/Versions/A/_CodeSignature"] {
      try files.createDirectory(at: app.appending(path: path), withIntermediateDirectories: true)
    }
    func plist(_ info: [String: Any], _ path: String) throws {
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: app.appending(path: path))
    }
    try plist(["CFBundleIdentifier": InstallGuide.identifier, "CFBundleExecutable": "AutospeakApp",
               "CFBundlePackageType": "APPL", "CFBundleShortVersionString": shipped.short,
               "CFBundleVersion": shipped.build], "Contents/Info.plist")
    try plist(["CFBundleExecutable": "llama", "CFBundlePackageType": "FMWK"],
              runtime + "/Versions/A/Resources/Info.plist")
    for path in ["Contents/_CodeSignature/CodeResources", runtime + "/Versions/A/_CodeSignature/CodeResources"] {
      try plist(["files2": [String: String]()], path)
    }
    for (path, data) in [("Contents/MacOS/AutospeakApp", executable),
                         ("Contents/MacOS/AutospeakInference", executable), (runtime + "/Versions/A/llama", library)] {
      let url = app.appending(path: path)
      try data.write(to: url)
      try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    for (path, target) in [("Versions/Current", "A"), ("llama", "Versions/Current/llama"),
                           ("Resources", "Versions/Current/Resources")] {
      try files.createSymbolicLink(atPath: app.appending(path: runtime + "/" + path).path, withDestinationPath: target)
    }
    try Data("APPL????".utf8).write(to: app.appending(path: "Contents/PkgInfo"))
    let icon = Data([0x69, 0x63, 0x6e, 0x73, 0, 0, 0, 16, 0x69, 0x63, 0x30, 0x37, 0, 0, 0, 8])
    try icon.write(to: app.appending(path: "Contents/Resources/AppIcon.icns"))
    for name in ["llama.cpp", "LiquidAI"] {
      try Data("License fixture\n".utf8).write(to: app.appending(path: "Contents/Resources/Licenses/" + name + ".txt"))
    }
  }

  func testPackagedCopiesNeedTheirRuntimeAndResources() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(path: "install-package-test-" + UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let runtime = "Contents/Frameworks/llama.framework"
    let helper = "Contents/MacOS/AutospeakInference"
    let library = runtime + "/Versions/A/llama"
    let resources = [runtime + "/Versions/A/Resources/Info.plist", "Contents/PkgInfo",
                     "Contents/_CodeSignature/CodeResources", runtime + "/Versions/A/_CodeSignature/CodeResources",
                     "Contents/Resources/AppIcon.icns", "Contents/Resources/Licenses/llama.cpp.txt",
                     "Contents/Resources/Licenses/LiquidAI.txt"]
    let links = [runtime + "/Versions/Current", runtime + "/llama", runtime + "/Resources"]
    for (name, executable, dylib) in [
      ("arm64", thinExecutable(), thinExecutable(dylib: true)),
      ("x86_64", thinExecutable(intel: true), thinExecutable(intel: true, dylib: true)),
      ("fat", universalExecutable(wide: false), universalExecutable(wide: false, dylib: true)),
      ("fat64", universalExecutable(wide: true), universalExecutable(wide: true, dylib: true))
    ] {
      let app = root.appending(path: name + "/Autospeak.app")
      try packagedApp(at: app, executable: executable, library: dylib)
      func read() -> InstalledCopy { .read(app, identifier: InstallGuide.identifier) }
      func replace(_ path: String, with replacement: ((URL) throws -> Void)? = nil) throws {
        let url = app.appending(path: path)
        let saved = root.appending(path: "saved")
        try files.moveItem(at: url, to: saved)
        if let replacement { try replacement(url) }
        XCTAssertEqual(read(), .incomplete(shipped), name + ": " + path)
        if replacement != nil { try files.removeItem(at: url) }
        try files.moveItem(at: saved, to: url)
        XCTAssertEqual(read(), .app(shipped), name + ": restored " + path)
      }
      XCTAssertEqual(read(), .app(shipped), name)
      let main = "Contents/MacOS/AutospeakApp"
      for path in ["Contents/MacOS", main, helper, library] + resources + links { try replace(path) }
      for (path, data) in [(main, executable), (helper, executable), (library, dylib)] {
        try replace(path) { url in
          try data.dropLast().write(to: url)
          try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
      }
      for path in resources {
        let data = try Data(contentsOf: app.appending(path: path))
        try replace(path) { try data.prefix(path.hasSuffix(".txt") ? 0 : 7).write(to: $0) }
      }
      for path in links {
        try replace(path) { try files.createSymbolicLink(atPath: $0.path, withDestinationPath: "missing") }
      }
      // A valid binary of the wrong kind or architecture is not the packaged runtime.
      for (path, data) in [(helper, dylib), (library, executable),
                           (helper, thinExecutable(intel: name != "x86_64")),
                           (library, thinExecutable(intel: name != "x86_64", dylib: true))] {
        try replace(path) { url in
          try data.write(to: url)
          try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
      }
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
    XCTAssertEqual(read(), .unrecognized)
    let binary = macOS.appending(path: "AutospeakApp")
    // Exercise the SwiftPM product as well as the compact synthetic slices
    // below. The actual load commands change with the SDK and build mode.
    let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "AutospeakApp")
    try Data(contentsOf: built, options: .mappedIfSafe).write(to: binary)
    XCTAssertEqual(read(), .app(older))
    let file = try FileHandle(forWritingTo: binary)
    try file.truncate(atOffset: 4096)
    try file.close()
    XCTAssertEqual(read(), .unrecognized)
    let arm = thinExecutable()
    let fat = universalExecutable(wide: false)
    let fat64 = universalExecutable(wide: true)
    for executable in [arm, thinExecutable(signature: true), thinExecutable(intel: true), fat, fat64] {
      try executable.write(to: binary)
      XCTAssertEqual(read(), .app(older))
      try executable.dropLast().write(to: binary)
      XCTAssertEqual(read(), .unrecognized)
    }
    var dylib = arm
    dylib[12] = 6
    var brokenCommand = arm
    brokenCommand[36] = 0
    var invalidEntry = arm
    invalidEntry[32 + 152 + 72 + 8 + 1] = 0x40
    var missingSignature = thinExecutable(signature: true)
    missingSignature[32 + 248 + 12] = 1 // One byte past the end of the file.
    var brokenSlice = fat
    brokenSlice[0xc000] = 0
    var shortSlice = fat
    shortSlice[8 + 12 + 2] = 0x40 // First slice ends before its declared __LINKEDIT.
    var overflow = fat64
    overflow.replaceSubrange(16..<24, with: repeatElement(UInt8.max, count: 8))
    for damaged in [Data("fixture".utf8), Data(arm.prefix(32)), Data(arm.prefix(0x4000)),
                    dylib, brokenCommand, invalidEntry, missingSignature, brokenSlice, shortSlice, overflow] {
      try damaged.write(to: binary)
      XCTAssertEqual(read(), .unrecognized)
    }
    try arm.write(to: binary)
    XCTAssertEqual(read(), .app(older))
    try write(InstallGuide.identifier, current)
    XCTAssertEqual(read(), .app(current))
    try write(InstallGuide.identifier, current, executable: "../MacOS/AutospeakApp")
    XCTAssertEqual(read(), .unrecognized)
    try write(InstallGuide.identifier, .init(short: "0.7.0", build: "other\ntext"))
    XCTAssertEqual(read(), .unrecognized)
    try write("com.example.other", current)
    XCTAssertEqual(read(), .unrecognized)
    try write(InstallGuide.identifier, current)

    // Links at any structural component cannot make a different app look installed.
    let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
    for component in [contents, macOS, contents.appending(path: "Info.plist"), macOS.appending(path: "AutospeakApp")] {
      let saved = root.appending(path: "saved")
      try files.moveItem(at: component, to: saved)
      try files.createSymbolicLink(at: component, withDestinationURL: saved)
      XCTAssertEqual(read(), .unrecognized, component.path)
      try files.removeItem(at: component)
      try files.moveItem(at: saved, to: component)
      XCTAssertEqual(read(), .app(current))
    }
    let saved = root.appending(path: "saved.app", directoryHint: .isDirectory)
    try files.moveItem(at: app, to: saved)
    try files.createSymbolicLink(at: app, withDestinationURL: saved)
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
    func render(_ name: String, _ copy: TemporaryCopy, version: AppVersion? = nil, dark: Bool = false, compact: Bool = false,
                _ prepare: (Finder) -> Void = { _ in }) async throws {
      let finder = Finder()
      prepare(finder)
      let window = InstallView.window(guide(copy, finder, version: version))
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
    let candidate = try packageVersion()
    try await render("install-update", .diskImage(image), version: candidate, dark: true) {
      $0.installed[app] = .app(self.shipped)
    }
    try await render("install-update-open", .diskImage(image), version: candidate, dark: true, compact: true) {
      $0.installed[app] = .app(self.shipped)
      $0.copies = [7]
    }
    try await render("install-name-taken", .diskImage(image)) { $0.installed[app] = .unrecognized }
    try await render("install-incomplete", .diskImage(image)) { $0.installed[app] = .incomplete(self.current) }
    try await render("install-newer", .diskImage(image), dark: true, compact: true) {
      $0.installed[app] = .incomplete(self.shipped)
    }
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
