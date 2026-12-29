import AppKit
import Combine
import Darwin
import MachO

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

struct AppVersion: Hashable {
  var short: String
  var build: String
  var label: String { "\(short) (\(build))" }
  func isOlder(than other: Self) -> Bool { build.compare(other.build, options: .numeric) == .orderedAscending }
}

/// Reads files directly because Bundle keeps an app's old values after Finder replaces it.
enum InstalledCopy: Equatable {
  case missing
  case app(AppVersion)
  /// The version is readable, but the packaged app isn't complete yet.
  case incomplete(AppVersion)
  /// Another app or anything else already using the name.
  case unrecognized

  static func read(_ url: URL, identifier: String) -> Self {
    let files = FileManager.default
    // A dangling link also occupies the name.
    let attributes: [FileAttributeKey: Any]
    do { attributes = try files.attributesOfItem(atPath: url.path) }
    catch {
      let failure = error as NSError
      return failure.domain == NSCocoaErrorDomain
        && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) ? .missing : .unrecognized
    }
    guard attributes[.type] as? FileAttributeType == .typeDirectory else { return .unrecognized }
    let contents = url.appendingPathComponent("Contents", isDirectory: true)
    let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
    let plist = contents.appendingPathComponent("Info.plist")
    let executable = macOS.appendingPathComponent("AutospeakApp")
    guard (try? files.attributesOfItem(atPath: contents.path)[.type]) as? FileAttributeType == .typeDirectory,
          let info = metadata(plist),
          info["CFBundleIdentifier"] as? String == identifier,
          info["CFBundleExecutable"] as? String == "AutospeakApp",
          let short = info["CFBundleShortVersionString"] as? String, validVersion(short),
          let build = info["CFBundleVersion"] as? String, validVersion(build) else { return .unrecognized }
    let version = AppVersion(short: short, build: build)
    // The first public disk image (build 15) and later include the inference
    // runtime even when the user only configures a command-line tool.
    let packaged = build.compare("15", options: .numeric) != .orderedAscending
    guard (try? files.attributesOfItem(atPath: macOS.path)[.type]) as? FileAttributeType == .typeDirectory,
          (try? files.attributesOfItem(atPath: executable.path)[.type]) as? FileAttributeType == .typeRegular,
          files.isExecutableFile(atPath: executable.path),
          let cpus = MacExecutable.architectures(executable) else {
      return packaged ? .incomplete(version) : .unrecognized
    }
    if packaged, !completePayload(in: contents, cpus: cpus) { return .incomplete(version) }
    return .app(version)
  }

  private static func metadata(_ url: URL) -> [String: Any]? {
    BundleFile.inspect(url) { file in
      guard file.size <= 1_048_576, let data = file.read(0, Int(file.size)) else { return nil }
      return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
  }

  private static func completePayload(in contents: URL, cpus: Set<cpu_type_t>) -> Bool {
    let files = FileManager.default
    let framework = "Frameworks/llama.framework"
    let runtime = framework + "/Versions/A"
    func item(_ name: String) -> URL { contents.appendingPathComponent(name, isDirectory: false) }
    // Check the directories before any children. Only the framework's
    // three relative aliases may be links.
    for path in ["Resources", "Resources/Licenses", "_CodeSignature", "Frameworks", framework,
                 framework + "/Versions", runtime, runtime + "/Resources", runtime + "/_CodeSignature"] {
      var info = stat()
      guard lstat(item(path).path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
    }
    for (link, value) in [("Versions/Current", "A"), ("llama", "Versions/Current/llama"),
                          ("Resources", "Versions/Current/Resources")] {
      guard (try? files.destinationOfSymbolicLink(atPath: item(framework + "/" + link).path)) == value else { return false }
    }
    let helper = item("MacOS/AutospeakInference")
    let library = item(runtime + "/llama")
    guard MacExecutable.architectures(helper) == cpus, MacExecutable.architectures(library, library: true) == cpus,
          files.isExecutableFile(atPath: helper.path), files.isExecutableFile(atPath: library.path) else { return false }

    func size(_ name: String) -> Int {
      var info = stat()
      guard lstat(item(name).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return 0 }
      return Int(info.st_size)
    }
    guard size("PkgInfo") == 8, size("Resources/Licenses/llama.cpp.txt") > 0,
          size("Resources/Licenses/LiquidAI.txt") > 0,
          metadata(item(runtime + "/Resources/Info.plist"))?["CFBundleExecutable"] as? String == "llama",
          metadata(item("_CodeSignature/CodeResources"))?["files2"] is [String: Any],
          metadata(item(runtime + "/_CodeSignature/CodeResources"))?["files2"] is [String: Any] else { return false }
    // Only the icon's header is needed to compare its declared and actual lengths.
    return BundleFile.inspect(item("Resources/AppIcon.icns")) { file in
      guard file.size > 8, let header = file.read(0, 8)?.machField(UInt64.self),
            header.bigEndian >> 32 == 0x69636e73 else { return false }
      return header.bigEndian & 0xffff_ffff == file.size
    } ?? false
  }

  private static func validVersion(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 32 && value.split(separator: ".", omittingEmptySubsequences: false)
      .allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
  }
}

/// Finder can replace a file mid-check. Bound reads by the size of the
/// opened file and never wait for a writer on a named pipe.
private struct BundleFile {
  private let fd: Int32
  let size: UInt64

  static func inspect<T>(_ url: URL, _ body: (Self) -> T?) -> T? {
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
    return body(Self(fd: fd, size: UInt64(info.st_size)))
  }

  func read(_ offset: UInt64, _ count: Int) -> Data? {
    guard count > 0, offset <= size, UInt64(count) <= size - offset else { return nil }
    var data = Data(count: count)
    let bytes = data.withUnsafeMutableBytes { buffer -> Int in
      guard let address = buffer.baseAddress else { return 0 }
      return pread(fd, address, count, off_t(offset))
    }
    return bytes == count ? data : nil
  }
}

/// A copy can have a plist and the start of an executable long before the
/// runtime arrives. Check file extents and architectures, not authenticity.
private struct MacExecutable {
  let file: BundleFile
  let library: Bool
  private var cpus = Set<cpu_type_t>()

  static func architectures(_ url: URL, library: Bool = false) -> Set<cpu_type_t>? {
    BundleFile.inspect(url) { file in
      var binary = Self(file: file, library: library)
      return binary.check() ? binary.cpus : nil
    }
  }

  private mutating func check() -> Bool {
    let size = file.size
    guard let start = file.read(0, MemoryLayout<mach_header_64>.size),
          let header = start.machField(mach_header_64.self) else { return false }
    if header.magic == MH_MAGIC_64 { return checkSlice(header, offset: 0, length: size) }

    // Universal headers and architecture tables are big-endian.
    guard let fat = start.machField(fat_header.self) else { return false }
    let wide = fat.magic.bigEndian == FAT_MAGIC_64
    let count = Int(fat.nfat_arch.bigEndian)
    let stride = wide ? MemoryLayout<fat_arch_64>.size : MemoryLayout<fat_arch>.size
    let table = MemoryLayout<fat_header>.size
    guard wide || fat.magic.bigEndian == FAT_MAGIC, (1...8).contains(count),
          let entries = file.read(UInt64(table), count * stride) else { return false }
    var slices = [Range<UInt64>]()
    for index in 0..<count {
      let offset, length: UInt64
      let cpu: cpu_type_t
      if wide {
        guard let arch = entries.machField(fat_arch_64.self, at: index * stride) else { return false }
        (offset, length, cpu) = (arch.offset.bigEndian, arch.size.bigEndian, arch.cputype.bigEndian)
      } else {
        guard let arch = entries.machField(fat_arch.self, at: index * stride) else { return false }
        (offset, length, cpu) = (UInt64(arch.offset.bigEndian), UInt64(arch.size.bigEndian), arch.cputype.bigEndian)
      }
      guard offset >= UInt64(table + entries.count), offset <= size, length <= size - offset,
            length >= UInt64(start.count), !slices.contains(where: { $0.overlaps(offset..<(offset + length)) }),
            let slice = file.read(offset, start.count)?.machField(mach_header_64.self), slice.cputype == cpu,
            checkSlice(slice, offset: offset, length: length) else { return false }
      slices.append(offset..<(offset + length))
    }
    return true
  }

  private mutating func checkSlice(_ header: mach_header_64, offset: UInt64, length: UInt64) -> Bool {
    let start = UInt64(MemoryLayout<mach_header_64>.size)
    let end = start + UInt64(header.sizeofcmds)
    guard header.magic == MH_MAGIC_64, header.filetype == (library ? MH_DYLIB : MH_EXECUTE),
          header.cputype == CPU_TYPE_ARM64 || header.cputype == CPU_TYPE_X86_64,
          cpus.insert(header.cputype).inserted,
          header.ncmds > 0, header.ncmds <= header.sizeofcmds / 8, header.sizeofcmds <= 256 * 1024, end <= length,
          let commands = file.read(offset + start, Int(header.sizeofcmds)) else { return false }
    var cursor = 0
    var textEnd: UInt64 = 0
    var entry: UInt64?
    var hasLibraryID = false
    for _ in 0..<header.ncmds {
      guard let command = commands.machField(load_command.self, at: cursor) else { return false }
      let count = Int(command.cmdsize)
      guard count >= MemoryLayout<load_command>.size, count.isMultiple(of: 8),
            count <= commands.count - cursor else { return false }
      if command.cmd == LC_SEGMENT_64 {
        guard count >= MemoryLayout<segment_command_64>.size,
              let segment = commands.machField(segment_command_64.self, at: cursor),
              count == MemoryLayout<segment_command_64>.size + Int(segment.nsects) * MemoryLayout<section_64>.size,
              segment.fileoff <= length, segment.filesize <= length - segment.fileoff else { return false }
        if segment.fileoff == 0, segment.initprot & VM_PROT_EXECUTE != 0 { textEnd = segment.filesize }
      } else if command.cmd == LC_ID_DYLIB {
        guard library, count >= MemoryLayout<dylib_command>.size else { return false }
        hasLibraryID = true
      } else if command.cmd == LC_MAIN {
        guard count >= MemoryLayout<entry_point_command>.size,
              let main = commands.machField(entry_point_command.self, at: cursor) else { return false }
        entry = main.entryoff
      } else if command.cmd == LC_CODE_SIGNATURE {
        guard count >= MemoryLayout<linkedit_data_command>.size,
              let signature = commands.machField(linkedit_data_command.self, at: cursor),
              UInt64(signature.dataoff) + UInt64(signature.datasize) <= length else { return false }
      }
      cursor += count
    }
    guard cursor == commands.count else { return false }
    if library { return hasLibraryID && entry == nil && textEnd > end }
    guard let entry else { return false }
    return entry >= end && entry < textEnd
  }
}

private extension Data {
  func machField<T: BitwiseCopyable>(_ type: T.Type, at offset: Int = 0) -> T? {
    guard MemoryLayout<T>.size <= count - offset else { return nil }
    return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) }
  }
}

/// Finder makes every change. This only shows both locations and follows along.
@MainActor final class InstallGuide: ObservableObject {
  nonisolated static let identifier = "com.alvin.autospeak"
  private static let sharedFolder = URL(filePath: "/Applications", directoryHint: .isDirectory)
  static let folders = [sharedFolder, URL.homeDirectory.appending(path: "Applications", directoryHint: .isDirectory)]

  enum Status: Equatable {
    case install
    case update(AppVersion)
    case incomplete
    case newerCopy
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
    var canInstall: (URL) -> Bool = InstallGuide.canInstall
    var otherCopies: () -> Set<pid_t> = {
      Set(NSRunningApplication.runningApplications(withBundleIdentifier: InstallGuide.identifier)
        .map(\.processIdentifier)).subtracting([getpid()])
    }
    var location: (pid_t) -> String? = {
      NSRunningApplication(processIdentifier: $0)?.bundleURL?.standardizedFileURL.path
    }
    var executableID: (URL) -> UInt64? = { app in
      let path = app.appendingPathComponent("Contents/MacOS/AutospeakApp").path
      let attributes = try? FileManager.default.attributesOfItem(atPath: path)
      return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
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
  @Published private(set) var installedCopyOpen = false
  @Published private(set) var openFailed = false
  @Published private(set) var folderNeedsCreation = false
  private let candidates: [URL]
  private let system: System
  private let onQuit: () -> Void
  private struct Installation: Hashable {
    let path: String
    let version: AppVersion
    let executableID: UInt64
  }
  private var openAtLaunch = Set<pid_t>()
  private var possibleInstallations = [pid_t: Set<Installation>]()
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
    folder = folders.first ?? Self.sharedFolder
    refresh()
  }

  var destination: URL { Self.app(in: folder) }
  private static func app(in folder: URL) -> URL { folder.appendingPathComponent("Autospeak.app", isDirectory: true) }

  /// A personal Applications folder may not exist yet. Finder creates it.
  nonisolated private static func canInstall(in folder: URL) -> Bool {
    let files = FileManager.default
    var parent = folder
    while true {
      do {
        let attributes = try files.attributesOfItem(atPath: parent.path)
        return attributes[.type] as? FileAttributeType == .typeDirectory && files.isWritableFile(atPath: parent.path)
      } catch {
        let failure = error as NSError
        guard failure.domain == NSCocoaErrorDomain,
              [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) else { return false }
        let next = parent.deletingLastPathComponent()
        guard next != parent else { return false }
        parent = next
      }
    }
  }

  var finderFolder: URL {
    var result = folder
    while !system.exists(result) {
      let parent = result.deletingLastPathComponent()
      guard parent != result else { break }
      result = parent
    }
    return result
  }

  func refresh() {
    guard !finished else { return }
    let open = system.otherCopies()
    if !checked { openAtLaunch = open }
    openAtLaunch.formIntersection(open)
    let found = candidates.map { ($0, system.read(Self.app(in: $0))) }
    let next = locate(found)
    let running = runningCopies(open, found: found, destination: Self.app(in: next.folder))
    if next.status == .installed, !running.isSubset(of: openAtLaunch) { quit(); return }
    let installedOpen = next.status == .installed && !running.isEmpty
    if installedCopyOpen != installedOpen { installedCopyOpen = installedOpen }
    if otherCopyOpen != !open.isEmpty { otherCopyOpen = !open.isEmpty }
    let needsCreation = !system.exists(next.folder)
    if folderNeedsCreation != needsCreation { folderNeedsCreation = needsCreation }
    // Finder fills in the new app over a moment. Don't call it damaged meanwhile.
    unreadable = next.status == .nameTaken ? unreadable + 1 : 0
    if next.status == .nameTaken, status != .nameTaken, checked, folder == next.folder, unreadable < 6 {
      // A formerly complete app may have been removed or replaced by a partial copy.
      if status == .installed { status = .install }
      return
    }
    checked = true
    // Avoid redrawing on every check.
    if folder != next.folder { folder = next.folder }
    if status != next.status { status = next.status }
  }

  /// Workspace may publish a PID before its URL. A process can only belong to
  /// a copy that stayed current and intact since we first saw that PID.
  private func runningCopies(_ open: Set<pid_t>, found: [(URL, InstalledCopy)], destination: URL) -> Set<pid_t> {
    possibleInstallations = possibleInstallations.filter { open.contains($0.key) }
    guard !open.isEmpty else { return [] }
    var current = Set<Installation>()
    for case (let folder, .app(let installed)) in found where !installed.isOlder(than: version) {
      let app = Self.app(in: folder)
      if let id = system.executableID(app) {
        current.insert(.init(path: app.standardizedFileURL.path, version: installed, executableID: id))
      }
    }
    var running = Set<pid_t>()
    for pid in open {
      var matches = possibleInstallations[pid]?.intersection(current) ?? current
      if let path = system.location(pid) {
        matches = matches.filter { $0.path == path }
        if !matches.isEmpty, path == destination.standardizedFileURL.path { running.insert(pid) }
      }
      // Keep an empty set until exit. Replacing an old app on disk cannot
      // upgrade the process already running from that path.
      possibleInstallations[pid] = matches
    }
    return running
  }

  private func locate(_ found: [(URL, InstalledCopy)]) -> (folder: URL, status: Status) {
    let source = copy.source
    let sourceExists = source.map(system.exists) ?? true
    guard let (preferred, item) = found.first(where: { system.canInstall($0.0) }) ?? found.first
    else { return (folder, .nameTaken) }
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
    // A later release may also use a different bundle layout. Never offer
    // this installer as a repair for a newer build.
    func partial(_ installed: AppVersion) -> Status {
      version.isOlder(than: installed) ? .newerCopy : .incomplete
    }
    for case (let folder, .app(let installed)) in found where folder != home && !installed.isOlder(than: version) {
      return (folder, .installed)
    }
    if let home, let item = found.first(where: { $0.0 == home })?.1 {
      if !sourceExists || item == .missing {
        leftFolder = true
        return (home, .moveBack)
      }
      if case .incomplete(let installed) = item { return (home, partial(installed)) }
      guard case .app(let installed) = item, !installed.isOlder(than: version) else { return (home, .nameTaken) }
      return (home, leftFolder || installed != version ? .installed : .moveOutAndBack)
    }
    for case (let folder, .incomplete(let installed)) in found where system.canInstall(folder) {
      return (folder, partial(installed))
    }
    if !sourceExists { return (preferred, .movedElsewhere) }
    for case (let folder, .app(let installed)) in found where system.canInstall(folder) { return (folder, .update(installed)) }
    if case .app(let installed) = item { return (preferred, .update(installed)) }
    return (preferred, item == .missing ? .install : .nameTaken)
  }

  /// Applications opens first so the app to drag stays in front.
  func showInFinder() {
    refresh()
    guard !finished else { return }
    switch status {
    case .installed, .incomplete, .newerCopy, .nameTaken, .moveOutAndBack:
      openFailed = false
      system.reveal(destination)
    case .moveBack, .movedElsewhere: openFailed = !system.open(finderFolder)
    case .install, .update:
      openFailed = !system.open(finderFolder)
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
