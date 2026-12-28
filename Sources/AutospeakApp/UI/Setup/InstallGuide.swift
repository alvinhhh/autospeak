import AppKit
import Combine

/// A copy on an installer disk or in the temporary folder created by App Translocation.
/// Builds outside an app bundle and apps in any writable folder run normally.
enum TemporaryCopy: Equatable {
  case diskImage(URL)
  case translocated(original: URL?)

  /// The file to move, never the randomized path.
  var source: URL? {
    switch self {
    case .diskImage(let url): url
    case .translocated(let original): original
    }
  }

  static func detect(arguments: [String] = [], bundle: URL = Bundle.main.bundleURL,
                     isReadOnly: (URL) -> Bool = Self.onReadOnlyDisk,
                     original: (URL) -> URL? = Self.originalURL) -> Self? {
    guard !arguments.contains(where: { $0.hasPrefix("--simulate-") }),
          bundle.isFileURL, bundle.pathExtension == "app" else { return nil }
    if isTranslocated(bundle) {
      guard let url = original(bundle), url.isFileURL, url.pathExtension == "app", !isTranslocated(url)
      else { return .translocated(original: nil) }
      return isReadOnly(url) ? .diskImage(url) : .translocated(original: url)
    }
    return isReadOnly(bundle) ? .diskImage(bundle) : nil
  }

  static func isTranslocated(_ url: URL) -> Bool {
    let parts = url.standardizedFileURL.pathComponents
    guard let i = parts.lastIndex(of: "AppTranslocation"), parts.count > i + 3 else { return false }
    return parts[i + 2] == "d" && (parts.starts(with: ["/", "private", "var", "folders"])
      || parts.starts(with: ["/", "var", "folders"]))
  }

  /// Network folders and the startup disk aren't removable installers.
  static func onReadOnlyDisk(_ url: URL) -> Bool {
    guard let disk = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey])
    else { return false }
    return disk.volumeIsReadOnly == true && disk.volumeIsLocal == true && disk.volumeIsRootFileSystem != true
  }

  /// Security exports this lookup without a public header. If it goes away,
  /// setup asks the user to find the download instead.
  static func originalURL(_ url: URL) -> URL? {
    typealias Lookup = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
    guard let library = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else { return nil }
    defer { dlclose(library) }
    guard let symbol = dlsym(library, "SecTranslocateCreateOriginalPathForURL") else { return nil }
    return unsafeBitCast(symbol, to: Lookup.self)(url as CFURL, nil)?.takeRetainedValue() as URL?
  }
}

struct AppVersion: Equatable {
  var short: String
  var build: String
  var label: String { "\(short) (\(build))" }
  func isOlder(than other: Self) -> Bool { build.compare(other.build, options: .numeric) == .orderedAscending }
}

/// Reads files directly because Bundle keeps an app's old values after Finder replaces it.
enum InstalledCopy: Equatable {
  case missing
  case app(AppVersion)
  /// Another app, an incomplete copy or anything else already using the name.
  case unrecognized

  static func read(_ url: URL, identifier: String) -> Self {
    let files = FileManager.default
    // A dangling link also occupies the name.
    guard let attributes = try? files.attributesOfItem(atPath: url.path) else { return .missing }
    guard attributes[.type] as? FileAttributeType == .typeDirectory else { return .unrecognized }
    let contents = url.appendingPathComponent("Contents", isDirectory: true)
    let plist = contents.appendingPathComponent("Info.plist")
    let executable = contents.appendingPathComponent("MacOS/AutospeakApp")
    guard let metadata = try? files.attributesOfItem(atPath: plist.path),
          metadata[.type] as? FileAttributeType == .typeRegular,
          let size = metadata[.size] as? NSNumber, size.uint64Value <= 1_048_576,
          let data = try? Data(contentsOf: plist),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          info["CFBundleIdentifier"] as? String == identifier,
          info["CFBundleExecutable"] as? String == "AutospeakApp",
          (try? files.attributesOfItem(atPath: executable.path)[.type]) as? FileAttributeType == .typeRegular,
          files.isExecutableFile(atPath: executable.path),
          let short = info["CFBundleShortVersionString"] as? String, validVersion(short),
          let build = info["CFBundleVersion"] as? String, validVersion(build) else { return .unrecognized }
    return .app(.init(short: short, build: build))
  }

  private static func validVersion(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 32 && value.split(separator: ".", omittingEmptySubsequences: false)
      .allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
  }
}

/// Finder makes every change. This only shows both locations and follows along.
@MainActor final class InstallGuide: ObservableObject {
  nonisolated static let identifier = "com.alvin.autospeak"
  static let folders = [URL(filePath: "/Applications", directoryHint: .isDirectory),
                        URL.homeDirectory.appending(path: "Applications", directoryHint: .isDirectory)]

  enum Status: Equatable {
    case install
    case update(AppVersion)
    case nameTaken
    /// macOS can still isolate a copy already in Applications until Finder moves it.
    case moveOutAndBack
    case moveBack
    case movedElsewhere
    case installed
  }

  @MainActor struct System {
    var read: (URL) -> InstalledCopy = { InstalledCopy.read($0, identifier: InstallGuide.identifier) }
    var exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    var otherCopies: () -> Set<pid_t> = {
      Set(NSRunningApplication.runningApplications(withBundleIdentifier: InstallGuide.identifier)
        .map(\.processIdentifier)).subtracting([getpid()])
    }
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var open: (URL) -> Bool = { NSWorkspace.shared.open($0) }
  }

  let copy: TemporaryCopy
  let version: AppVersion
  @Published private(set) var status = Status.install
  /// The Applications folder in use, for everyone or for this account only.
  @Published private(set) var folder: URL
  @Published private(set) var otherCopyOpen = false
  @Published private(set) var openFailed = false
  private let candidates: [URL]
  private let system: System
  private let onQuit: () -> Void
  private let openAtLaunch: Set<pid_t>
  private var isolatedFolder: URL?
  private var leftFolder = false
  private var unreadable = 0
  private var checked = false
  private var finished = false

  init(copy: TemporaryCopy, version: AppVersion, folders: [URL] = InstallGuide.folders,
       system: System = .init(), onQuit: @escaping () -> Void) {
    self.copy = copy
    self.version = version
    self.system = system
    self.onQuit = onQuit
    candidates = folders
    folder = folders[0]
    openAtLaunch = system.otherCopies()
    refresh()
  }

  var destination: URL { Self.app(in: folder) }
  private static func app(in folder: URL) -> URL { folder.appendingPathComponent("Autospeak.app", isDirectory: true) }

  func refresh() {
    guard !finished else { return }
    let open = system.otherCopies()
    // The user opened another copy, normally the one just installed.
    // Leave so it has the only setup window and the disk image can eject.
    guard open.isSubset(of: openAtLaunch) else { quit(); return }
    let next = locate()
    // Finder fills in the new app over a moment. Don't call it damaged meanwhile.
    unreadable = next.status == .nameTaken ? unreadable + 1 : 0
    if next.status == .nameTaken, status != .nameTaken, checked, unreadable < 6 { return }
    checked = true
    // Avoid redrawing on every check.
    if folder != next.folder { folder = next.folder }
    if status != next.status { status = next.status }
    if otherCopyOpen != !open.isEmpty { otherCopyOpen = !open.isEmpty }
  }

  private func locate() -> (folder: URL, status: Status) {
    let source = copy.source
    let sourceExists = source.map(system.exists) ?? true
    let found = candidates.map { ($0, system.read(Self.app(in: $0))) }
    if !checked {
      isolatedFolder = candidates.first { Self.app(in: $0).standardizedFileURL.path == source?.standardizedFileURL.path }
      // macOS may not report the original path. Only an identical build
      // already present at launch could be the isolated copy. Never ask
      // someone to move a running app or a copy just installed in Finder.
      if source == nil, openAtLaunch.isEmpty {
        isolatedFolder = found.first { $0.1 == .app(version) }?.0
      }
    }
    let home = isolatedFolder
    for case (let folder, .app(let installed)) in found where folder != home && !installed.isOlder(than: version) {
      return (folder, .installed)
    }
    if let home, let item = found.first(where: { $0.0 == home })?.1 {
      if !sourceExists || item == .missing {
        leftFolder = true
        return (home, .moveBack)
      }
      guard case .app(let installed) = item, !installed.isOlder(than: version) else { return (home, .nameTaken) }
      return (home, leftFolder || installed != version ? .installed : .moveOutAndBack)
    }
    if !sourceExists { return (candidates[0], .movedElsewhere) }
    for case (let folder, .app(let installed)) in found { return (folder, .update(installed)) }
    return (candidates[0], found[0].1 == .missing ? .install : .nameTaken)
  }

  /// Applications opens first so the app to drag stays in front.
  func showInFinder() {
    refresh()
    guard !finished else { return }
    switch status {
    case .installed: system.reveal(destination)
    case .nameTaken, .moveOutAndBack: system.reveal(destination)
    case .moveBack, .movedElsewhere: openFailed = !system.open(folder)
    case .install, .update:
      openFailed = !system.open(folder)
      if let source = copy.source { system.reveal(source) }
    }
  }

  func quit() {
    guard !finished else { return }
    finished = true
    onQuit()
  }
}

/// Runs instead of the menu bar app, before preferences, permissions, models or
/// keyboard handling are created. Closing the window quits the temporary copy.
@MainActor final class InstallController: NSObject, NSApplicationDelegate {
  private let guide: InstallGuide
  private var window: NSWindow?
  private var timer: Timer?

  init(_ copy: TemporaryCopy) {
    let info = Bundle.main.infoDictionary
    guide = InstallGuide(copy: copy, version: .init(short: info?["CFBundleShortVersionString"] as? String ?? "",
                                                    build: info?["CFBundleVersion"] as? String ?? "")) {
      NSApp.terminate(nil)
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    Self.installCommands()
    let window = InstallView.window(guide)
    self.window = window
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
    let timer = Timer(timeInterval: 1, repeats: true) { [weak guide] _ in
      MainActor.assumeIsolated { guide?.refresh() }
    }
    timer.tolerance = 0.2
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  func applicationDidBecomeActive(_ notification: Notification) { guide.refresh() }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    window?.makeKeyAndOrderFront(nil)
    return false
  }

  private static func installCommands() {
    let bar = NSMenu()
    let app = NSMenu(title: "Autospeak")
    bar.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = app
    app.addItem(withTitle: "Quit Autospeak", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let window = NSMenu(title: "Window")
    bar.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = window
    window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    window.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    NSApp.mainMenu = bar
  }
}
