import AppKit
import AutospeakCore
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
  case suggestions = "Suggestions"
  case models = "Models"
  case history = "History"
  case privacy = "Apps & Privacy"
  case shortcuts = "Shortcuts"
  case setup = "Setup"
  var id: Self { self }

  var symbol: String {
    switch self {
    case .suggestions: "text.bubble"
    case .models: "cpu"
    case .history: "clock"
    case .privacy: "hand.raised"
    case .shortcuts: "keyboard"
    case .setup: "slider.horizontal.3"
    }
  }
}

struct SystemAccess: Equatable {
  var accessibility: Bool
  var recording: Bool
  var ready: Bool { accessibility && recording }
}

enum LocalAvailability {
  case unsupported, missing, ready
  static var current: Self {
    guard LocalModel.supported else { return .unsupported }
    return LocalModel.installed ? .ready : .missing
  }
}

/// Window state stays independent of the active chat. Navigation shouldn't
/// cancel a download, reset a custom ID or save an unfinished model change.
@MainActor final class SettingsSession: ObservableObject {
  @Published var page: SettingsPage
  @Published var access: SystemAccess
  @Published var local: LocalAvailability
  @Published var downloadTask: Task<Void, Never>?
  @Published var downloadProgress: LocalModel.DownloadProgress?
  @Published var downloadIssue: String?
  @Published private(set) var modelVerified = false
  @Published private(set) var needsRepair = false
  private var transferNumber = 0
  @Published var selection: CLISelection
  @Published var models: [CodexModel]
  private var catalogLoaded: Bool
  @Published var check = LoginCheck.unchecked
  @Published var customWindow = false
  var loginTask: Task<Void, Never>?

  enum LoginCheck: String {
    case unchecked = "Check Sign-In"
    case checking = "Checking…"
    case signedIn = "Signed in"
    case unavailable = "Sign-in unconfirmed"
  }

  let requestAccessibility: () -> Void
  let requestRecording: () -> Void
  let showPermissionGuide: (MacPermission) -> Void
  let demo: () -> Void
  let clear: () -> Void
  let setup: () -> Void
  let localModelVerified: () -> Void
  let signedIn: (AutospeakConfig) -> Void

  init(config: AutospeakConfig, page: SettingsPage, access: SystemAccess, local: LocalAvailability,
       models: [CodexModel]?, requestAccessibility: @escaping () -> Void = {},
       requestRecording: @escaping () -> Void = {}, showPermissionGuide: @escaping (MacPermission) -> Void = { _ in },
       demo: @escaping () -> Void = {},
       clear: @escaping () -> Void = {}, setup: @escaping () -> Void = {},
       localModelVerified: @escaping () -> Void = {}, signedIn: @escaping (AutospeakConfig) -> Void = { _ in }) {
    self.page = page
    self.access = access
    self.local = local
    self.models = models ?? []
    catalogLoaded = models != nil
    selection = CLISelection(config, models: models ?? [])
    self.requestAccessibility = requestAccessibility
    self.requestRecording = requestRecording
    self.showPermissionGuide = showPermissionGuide
    self.demo = demo
    self.clear = clear
    self.setup = setup
    self.localModelVerified = localModelVerified
    self.signedIn = signedIn
  }

  /// First run and permission repair need no model catalog. Load it off the
  /// main thread only when Models opens, without overwriting a staged edit.
  func loadCatalog(ifUnchangedFrom config: AutospeakConfig) async {
    guard !catalogLoaded else { return }
    let result = await Task.detached(priority: .userInitiated) { CodexModel.available() }.value
    guard !Task.isCancelled, !catalogLoaded else { return }
    let untouched = selection == CLISelection(config, models: models)
    models = result
    catalogLoaded = true
    if untouched { selection = CLISelection(config, models: models) }
  }

  func refreshLocalStatus() {
    guard downloadTask == nil else { return }
    let status = LocalAvailability.current
    if status != .ready { modelVerified = false }
    local = status == .ready && needsRepair ? .missing : status
  }

  func checkModel(check: @escaping @Sendable () async throws -> Void = { try await LocalModel.checkInstallation() }) {
    guard local == .ready, downloadTask == nil else { return }
    modelVerified = false
    downloadProgress = .verifying
    downloadTask = Task { [weak self] in
      defer { self?.downloadTask = nil; self?.downloadProgress = nil }
      do {
        try await check()
        guard !Task.isCancelled else { return }
        self?.modelVerified = true
        self?.localModelVerified()
      } catch {
        if Task.isCancelled { return }
        self?.needsRepair = true
        self?.local = .missing
        self?.downloadIssue = "Model verification failed. Select Repair to download it again."
      }
    }
  }

  typealias Download = @Sendable (@escaping @Sendable (LocalModel.DownloadProgress) -> Void) async throws -> Void
  func downloadModel(install: @escaping Download = { try await LocalModel.download(report: $0) }) {
    guard local == .missing, downloadTask == nil else { return }
    transferNumber &+= 1
    let transfer = transferNumber
    downloadIssue = nil
    downloadProgress = .downloading(0)
    let report: @Sendable (LocalModel.DownloadProgress) -> Void = { [weak self] progress in
      Task { @MainActor [weak self] in
        guard let self, self.transferNumber == transfer, self.downloadTask != nil,
              case .downloading(let previous) = self.downloadProgress else { return }
        if case .downloading(let percent) = progress, percent <= previous { return }
        self.downloadProgress = progress
      }
    }
    downloadTask = Task { [weak self] in
      defer {
        self?.transferNumber &+= 1
        self?.downloadTask = nil
        self?.downloadProgress = nil
      }
      do {
        try await install(report)
        guard !Task.isCancelled else { return }
        self?.modelVerified = true
        self?.needsRepair = false
        self?.local = .ready
        self?.localModelVerified()
      } catch {
        guard !Task.isCancelled else { return }
        switch error {
        case CocoaError.fileWriteOutOfSpace:
          self?.downloadIssue = "Free up 731 MB and retry."
        case CocoaError.fileWriteNoPermission:
          self?.downloadIssue = "Check write permissions for ~/Library/Application Support/Autospeak/Models."
        case URLError.cannotDecodeContentData:
          self?.downloadIssue = "The downloaded file failed verification. Retry the download."
        default:
          self?.downloadIssue = "Download failed. Check your connection and try again."
        }
      }
    }
  }

  func resetCheck() {
    loginTask?.cancel()
    loginTask = nil
    check = .unchecked
  }

  func checkSignIn(_ config: AutospeakConfig,
                   verify: @escaping @Sendable (AutospeakConfig) async -> Bool = { await CLIBackend.checkSignIn($0) }) {
    resetCheck()
    check = .checking
    loginTask = Task { [weak self] in
      let ok = await verify(config)
      guard !Task.isCancelled, let self else { return }
      check = ok ? .signedIn : .unavailable
      if ok { signedIn(config) }
      if config.provider == .codex {
        catalogLoaded = false
        await loadCatalog(ifUnchangedFrom: config)
        guard !Task.isCancelled else { return }
      }
      loginTask = nil
    }
  }
}

extension Color {
  static let autospeak = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      ? NSColor(srgbRed: 0.715, green: 0.66, blue: 1, alpha: 1)
      : NSColor(srgbRed: 0.335, green: 0.215, blue: 0.79, alpha: 1)
  })
  static let autospeakSecondary = Color(nsColor: NSColor(name: nil) { appearance in
    let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    return NSColor(srgbRed: dark ? 0.76 : 0.36, green: dark ? 0.76 : 0.36, blue: dark ? 0.8 : 0.40, alpha: 1)
  })
  static let autospeakFill = Color(red: 0.345, green: 0.225, blue: 0.8)
}

struct SettingsCard<Content: View>: View {
  let title: String
  let content: Content

  init(_ title: String = "", @ViewBuilder content: () -> Content) {
    self.title = title
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if !title.isEmpty {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
      }
      VStack(alignment: .leading, spacing: 0) { content }
        .padding(.horizontal, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.09), lineWidth: 1))
    }
  }
}

struct SettingRow<Control: View>: View {
  let title: String
  let note: String?
  let control: Control
  init(_ title: String, _ note: String? = nil, @ViewBuilder control: () -> Control) {
    self.title = title
    self.note = note
    self.control = control()
  }

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 3) {
        Text(title).fixedSize(horizontal: false, vertical: true)
        if let note { SettingsHint(note) }
      }
      Spacer(minLength: 0)
      control.layoutPriority(1)
    }
    .padding(.vertical, 11)
  }
}

struct SettingsHint: View {
  let text: String
  init(_ text: String) { self.text = text }
  var body: some View {
    Text(text).font(.callout).foregroundStyle(Color.autospeakSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}

struct SettingSwitch: View {
  let title: String
  let note: String?
  @Binding var value: Bool
  init(_ title: String, _ note: String? = nil, value: Binding<Bool>) {
    self.title = title
    self.note = note
    _value = value
  }

  var body: some View {
    Toggle(isOn: $value) {
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
        if let note { SettingsHint(note) }
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
    .toggleStyle(.switch).controlSize(.small)
    .accessibilityLabel(Text(title))
    .accessibilityHint(Text(note ?? ""))
    .padding(.vertical, 11)
  }
}

struct KeyLabel: View {
  let key: String
  var body: some View {
    Text(key).font(.system(size: 12, weight: .medium, design: .rounded))
      .padding(.horizontal, 7).frame(minWidth: 23, minHeight: 21)
      .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 5))
      .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.22)))
  }
}

private struct SidebarMaterial: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .sidebar
    view.blendingMode = .behindWindow
    return view
  }
  func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct SettingsView: View {
  @ObservedObject var c: AutospeakCoordinator
  @ObservedObject var session: SettingsSession
  @FocusState private var focusedPage: SettingsPage?
  static let size = CGSize(width: 822, height: 664)
  static let minimum = CGSize(width: 736, height: 500)

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 9) {
        AutospeakIcon().frame(width: 40, height: 40).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          Text("Autospeak").font(.system(size: 16, weight: .semibold))
          HStack(spacing: 5) {
            Circle().fill(!session.access.ready ? .orange : c.config.isEnabled ? .green : .secondary)
              .frame(width: 7, height: 7).accessibilityHidden(true)
            Text(!session.access.ready ? "Setup needed" : c.config.isEnabled ? "Active" : "Paused")
              .font(.callout).foregroundStyle(Color.autospeakSecondary)
          }
        }
      }
      .padding(.horizontal, 9).padding(.bottom, 23)
      ForEach(SettingsPage.allCases) { page in
        let selected = session.page == page
        Button {
          session.page = page
        } label: {
          HStack(spacing: 10) {
            Image(systemName: page.symbol).font(.system(size: 15)).frame(width: 19)
              .foregroundStyle(selected ? Color.white : .autospeak)
              .accessibilityHidden(true)
            Text(page.rawValue).fontWeight(selected ? .semibold : .regular)
            Spacer(minLength: 0)
            if page == .setup, !session.access.ready {
              Image(systemName: "exclamationmark.circle.fill").accessibilityLabel("Permissions needed")
            }
          }
          .foregroundStyle(selected ? Color.white : .primary)
          .padding(.horizontal, 11).frame(height: 35)
          .background(selected ? Color.autospeakFill : .clear, in: RoundedRectangle(cornerRadius: 9))
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedPage, equals: page)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings." + String(describing: page))
        .padding(.bottom, 3)
      }
      Spacer(minLength: 8)
      if session.page != .setup || c.config.isEnabled {
        Divider().padding(.bottom, 13)
        Button {
          c.config.isEnabled.toggle()
        } label: {
          Label(c.config.isEnabled ? "Pause Autospeak" : "Enable Autospeak",
                systemImage: c.config.isEnabled ? "pause.circle" : "play.circle")
            .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .disabled(!c.config.isEnabled && !session.access.ready)
      }
    }
    .onMoveCommand { direction in
      let pages = SettingsPage.allCases
      guard let focusedPage, let index = pages.firstIndex(of: focusedPage),
            direction == .down || direction == .up else { return }
      let next = min(pages.count - 1, max(0, index + (direction == .down ? 1 : -1)))
      session.page = pages[next]
      self.focusedPage = session.page
    }
    .padding(.horizontal, 13).padding(.top, 46).padding(.bottom, 17)
    .frame(width: 201)
    .background(SidebarMaterial())
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Settings pages")
  }

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      Rectangle().fill(.primary.opacity(0.12)).frame(width: 1)
      VStack(alignment: .leading, spacing: 0) {
        Text(session.page.rawValue).font(.system(size: 24, weight: .semibold))
          .accessibilityAddTraits(.isHeader)
          .padding(.top, 33).padding(.bottom, 13).padding(.horizontal, 28)
        ScrollView {
          VStack(alignment: .leading, spacing: 17) {
            switch session.page {
            case .suggestions: SuggestionSettings(c: c, session: session)
            case .models: ModelSettings(c: c, session: session)
            case .history: HistorySettings(c: c, session: session)
            case .privacy: PrivacySettings(c: c)
            case .shortcuts: ShortcutSettings(c: c, session: session)
            case .setup: SetupSettings(c: c, session: session)
            }
          }
          .frame(maxWidth: 690, alignment: .leading)
          .padding(.horizontal, 28).padding(.bottom, 26).padding(.top, 3)
          .frame(maxWidth: .infinity)
        }
        .id(session.page)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(Color(nsColor: .windowBackgroundColor))
    }
    .tint(Color.autospeakFill)
    .ignoresSafeArea()
  }
}

extension NSWindow {
  /// A hosting view installed directly as the window content can reset
  /// contentMinSize during subsequent SwiftUI layout passes.
  func host<Content: View>(_ root: Content, minimum: CGSize) {
    let container = NSView(frame: CGRect(origin: .zero, size: frame.size))
    let hostedView = NSHostingView(rootView: root)
    hostedView.sizingOptions = []
    hostedView.frame = container.bounds
    hostedView.autoresizingMask = [.width, .height]
    container.addSubview(hostedView)
    contentView = container
    contentMinSize = minimum
  }
}

@MainActor enum SettingsWindow {
  static func make(_ c: AutospeakCoordinator, session: SettingsSession, restoreFrame: Bool = true) -> NSWindow {
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: SettingsView.size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.title = "Autospeak Settings"
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    window.host(SettingsView(c: c, session: session), minimum: SettingsView.minimum)
    window.setContentSize(SettingsView.size)
    if restoreFrame {
      window.center()
      window.setFrameAutosaveName("AutospeakSettings")
    }
    return window
  }

  /// Accessory apps have no default Edit menu. Give text fields the same
  /// editing commands as standard macOS controls when our own app is active.
  static func installCommands(target: MenuBarController) {
    guard NSApplication.shared.mainMenu == nil else { return }
    let bar = NSMenu()
    let app = NSMenu(title: "Autospeak")
    bar.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = app
    app.addItem(withTitle: "Settings…", action: #selector(MenuBarController.openSettings), keyEquivalent: ",").target = target
    app.addItem(.separator())
    app.addItem(withTitle: "Quit Autospeak", action: #selector(MenuBarController.quit), keyEquivalent: "q").target = target
    let file = NSMenu(title: "File")
    bar.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = file
    file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    let edit = NSMenu(title: "Edit")
    bar.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = edit
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    NSApplication.shared.mainMenu = bar
  }
}
