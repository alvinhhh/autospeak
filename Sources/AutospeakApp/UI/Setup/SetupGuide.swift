import AppKit
import AutospeakCore
import Combine

enum MacPermission: String, CaseIterable, Sendable {
  case screen = "Privacy_ScreenCapture"
  case accessibility = "Privacy_Accessibility"

  var name: String {
    switch self {
    case .screen: "Screen & System Audio Recording"
    case .accessibility:
      if #available(macOS 27, *) { "Device Control and Data Access" }
      else { "Accessibility" }
    }
  }

  var settingsURL: URL {
    URL(string: "x-apple.systempreferences:com.apple.preference.security?" + rawValue)!
  }

  var actionName: String {
    switch self {
    case .screen: "Request Screen Access"
    case .accessibility:
      if #available(macOS 27, *) { "Request Device Control" }
      else { "Request Accessibility" }
    }
  }

  var title: String {
    switch self {
    case .screen: "Screen access"
    case .accessibility:
      if #available(macOS 27, *) { "Device control" }
      else { "Accessibility" }
    }
  }

  func granted(in access: SystemAccess) -> Bool {
    self == .screen ? access.recording : access.accessibility
  }
}

extension SystemAccess {
  var missing: MacPermission? { MacPermission.allCases.first { !$0.granted(in: self) } }
}

struct SetupExample {
  private static let suggestions = ["yeah, what time?", "how about 10?", "i’m free after lunch"]
  private(set) var index = 0
  private(set) var accepted = false
  var text: String { Self.suggestions[index] }
  mutating func accept() { accepted = true }
  mutating func next() {
    if !accepted { index = (index + 1) % Self.suggestions.count }
    accepted = false
  }
}

/// Only the introductory step is remembered. After a system restart the OS
/// grants, installed models and saved preferences remain authoritative.
struct SetupLaunch {
  static let startedKey = "AutospeakSetupStarted"
  static let requestedKey = "AutospeakSetupRequested"
  let needsSetup: Bool
  let skipWelcome: Bool

  init(saved: Bool, corrupted: Bool, started: Bool, simulated: Bool) {
    needsSetup = !simulated && (!saved || corrupted)
    skipWelcome = needsSetup && started
  }
}

/// A setup window can close while macOS is still launching the new copy.
/// Join that launch across windows and allow a retry only on failure.
@MainActor final class SetupRelaunch {
  private var pending: Task<Bool, Never>?

  func run(_ open: @escaping @MainActor () async -> Bool) async -> Bool {
    if let pending { return await pending.value }
    let task = Task { await open() }
    pending = task
    let success = await task.value
    if !success { pending = nil }
    return success
  }
}

@MainActor final class SetupGuide: ObservableObject {
  enum Stage: Int, CaseIterable {
    case welcome, screen, accessibility, model, apps
    init(_ permission: MacPermission) {
      self = permission == .screen ? .screen : .accessibility
    }
    var permission: MacPermission? {
      switch self {
      case .screen: .screen
      case .accessibility: .accessibility
      default: nil
      }
    }
  }

  enum Purpose { case firstRun, edit, repair }
  enum PermissionAction: Equatable {
    case request(MacPermission), settings, restart

    var title: String {
      switch self {
      case .request(let permission): permission.actionName
      case .settings: "Open System Settings"
      case .restart: "Quit & Reopen"
      }
    }
  }

  let purpose: Purpose
  let original: AutospeakConfig
  let session: SettingsSession
  let appURL: URL?
  let onStart: () -> Void
  let onFinish: (AutospeakConfig) -> Void
  let onClose: () -> Void
  let onRecheck: () -> Void
  /// macOS shows its own prompt once. Later requests need System Settings.
  let asked: Set<MacPermission>
  let onRequest: (MacPermission) -> Void
  let onShowDragGuide: (MacPermission, URL) -> Void
  /// The next step is ready while System Settings may still cover this window.
  let onGranted: () -> Void

  @Published private(set) var stage: Stage
  @Published private(set) var requested = Set<MacPermission>()
  @Published var example = SetupExample()
  @Published var local: Bool
  @Published var cli: CLISelection
  @Published var apps: Set<SupportedChatApp>
  @Published var automatic: Bool
  typealias Tool = ExecutableChecks.Tool
  @Published private var tools = [Tool: ExecutableChecks.Result]()
  @Published private(set) var confirmation: Task<Void, Never>?
  @Published private(set) var needsRestart = false
  @Published private(set) var openFailed = false
  @Published private(set) var restarting = false
  @Published private(set) var restartFailed = false
  @Published private(set) var resetting = false
  @Published private(set) var resetFailed = false
  private let relaunch: ((URL) async -> Bool)?
  private let resetPermission: ((MacPermission) async -> Bool)?
  private var completed = false
  private var lookupVersion = 0
  private var choseProvider = false
  private let checks: ExecutableChecks
  private let openURL: (URL) -> Bool
  private var restore: Stage = .model
  private var permissionVisit = 0

  init(config: AutospeakConfig, session: SettingsSession, purpose: Purpose,
       skipWelcome: Bool = false, asked: Set<MacPermission> = [], appURL: URL? = Bundle.main.bundleURL,
       resolve: ExecutableChecks.Resolver? = nil, checkTimeout: Duration = .seconds(4),
       openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
       relaunch: ((URL) async -> Bool)? = nil,
       resetPermission: ((MacPermission) async -> Bool)? = nil,
       onShowDragGuide: @escaping (MacPermission, URL) -> Void = { _, _ in },
       onRequest: @escaping (MacPermission) -> Void = { _ in }, onGranted: @escaping () -> Void = {},
       onStart: @escaping () -> Void = {}, onRecheck: @escaping () -> Void = {},
       onFinish: @escaping (AutospeakConfig) -> Void = { _ in }, onClose: @escaping () -> Void = {}) {
    self.purpose = purpose
    self.original = config
    self.session = session
    self.appURL = appURL?.isFileURL == true && appURL?.pathExtension == "app" ? appURL : nil
    checks = resolve.map { ExecutableChecks(timeout: checkTimeout, resolve: $0) } ?? .shared
    self.openURL = openURL
    self.asked = asked
    self.relaunch = relaunch
    self.resetPermission = resetPermission
    self.onShowDragGuide = onShowDragGuide
    self.onRequest = onRequest
    self.onGranted = onGranted
    self.onStart = onStart
    self.onRecheck = onRecheck
    self.onFinish = onFinish
    self.onClose = onClose
    cli = CLISelection(config, models: session.models)
    local = purpose == .firstRun ? session.local != .unsupported : config.usesLocalModel
    apps = config.enabledApps
    automatic = config.conversation.automaticSuggestions
    if purpose == .repair {
      stage = session.access.missing.map(Stage.init) ?? .apps
      restore = .apps
    } else {
      stage = skipWelcome ? (session.access.missing.map(Stage.init) ?? .model) : .welcome
    }
  }

  var canContinue: Bool {
    guard !completed, !recovering, !checkingChoice else { return false }
    if stage == .welcome || stage.permission != nil { return true }
    guard session.access.ready else { return false }
    if purpose == .repair { return true }
    guard local ? session.local == .ready : (executable(for: cli.provider) != nil && cli.valid) else { return false }
    return stage != .apps || !apps.isEmpty
  }

  var proposal: AutospeakConfig { applying(to: original) }

  /// Preserve changes made with the menu bar while this window was open,
  /// especially an explicit pause or a switch to on-device replies.
  func applying(to current: AutospeakConfig) -> AutospeakConfig {
    if purpose == .repair { return current }
    var config = current
    let changedRoute = purpose == .firstRun || local != original.usesLocalModel
    // A catalog arriving during setup can change how the same ID is displayed.
    // Apply only edited tool settings. The Models page owns speed preferences.
    if !local && (changedRoute || cli.applyingTool(to: original) != original) {
      config = cli.applyingTool(to: current)
    }
    if changedRoute && config.usesLocalModel != local {
      config.setInlineRoute(onDevice: local)
      // Local setup includes Refresh unless the user chose the tool for it.
      if local && !current.refreshWithCodex { config.refreshesOnDevice = true }
    }
    if purpose == .firstRun {
      config.enabledApps = apps
    } else {
      config.enabledApps.formUnion(apps.subtracting(original.enabledApps))
      config.enabledApps.subtract(original.enabledApps.subtracting(apps))
    }
    if (purpose == .firstRun || automatic != original.conversation.automaticSuggestions),
       config.conversation.automaticSuggestions != automatic {
      config.conversation.automaticSuggestions = automatic
    }
    if purpose == .firstRun { config.isEnabled = true }
    return config
  }

  func selectProvider(_ provider: ReplyProvider) {
    choseProvider = true
    guard cli.provider != provider else { return }
    var config = original
    config.provider = provider
    cli = CLISelection(config, models: session.models)
  }

  func selectModel(_ value: String) {
    var selection = cli
    selection.changeModel(value, config: original)
    // The setup field is always editable. An empty ID selects the tool's default.
    if selection.model.isEmpty { selection.custom = false }
    cli = selection
  }

  func chooseLocal(_ value: Bool) {
    local = value
    suggestInstalledProvider()
  }

  var localRoutingNote: String {
    let config = proposal
    if !checking(config.provider),
       executable(for: config.provider) == nil || !config.provider.acceptsModel(config.providerModel) {
      return config.refreshesOnDevice ? "More Details requires a command-line tool."
        : "Refresh and More Details require a command-line tool."
    }
    let actions = config.refreshesOnDevice ? "More Details sends" : "Refresh and More Details send"
    return "\(actions) chat text to \(config.provider.title)."
  }

  var routingSummary: String {
    let config = proposal
    let refresh = session.local == .ready ? "Refresh runs on this Mac."
      : "Refresh (⌥R) needs the local model. Download it or change Refresh in Models."
    if !automatic {
      return config.refreshesOnDevice ? "\(refresh) \(localRoutingNote)" : localRoutingNote
    }
    if config.usesLocalModel { return "Inline replies run on this Mac. \(localRoutingNote)" }
    let tool = "Automatic replies send chat text to \(config.provider.title) and may count toward your plan."
    return config.refreshesOnDevice ? "\(tool) \(refresh)" : tool
  }

  private func tool(_ provider: ReplyProvider) -> Tool {
    if !local, cli.provider == provider { return Tool(provider: provider, path: cli.customPath) }
    var config = original
    config.provider = provider
    return Tool(provider: provider, path: config.providerExecutable)
  }

  var lookupTargets: [Tool] { ReplyProvider.allCases.map(tool) }
  func checking(_ provider: ReplyProvider) -> Bool { tools[tool(provider)] == nil }
  func executable(for provider: ReplyProvider) -> URL? { tools[tool(provider)]?.executable }
  func unavailableHint(for provider: ReplyProvider) -> String {
    (tools[tool(provider)] ?? .missing).hint(for: provider)
  }

  private func suggestInstalledProvider() {
    guard purpose == .firstRun, !local, !choseProvider,
          !checking(cli.provider), executable(for: cli.provider) == nil else { return }
    // Prefer the same tool regardless of which filesystem check finished first.
    for provider in ReplyProvider.allCases {
      if checking(provider) { return }
      if executable(for: provider) != nil {
        var config = original
        config.provider = provider
        cli = CLISelection(config, models: session.models)
        return
      }
    }
  }

  /// Inspect files only. Never run a provider or a sign-in command during setup.
  func detectProviders() async {
    guard !Task.isCancelled, !completed, !checkingChoice else { return }
    lookupVersion &+= 1
    let version = lookupVersion
    let targets = lookupTargets
    let checks = self.checks
    tools.removeAll()
    await withTaskGroup(of: (Tool, ExecutableChecks.Result).self) { group in
      for target in targets {
        _ = group.addTaskUnlessCancelled { (target, await checks.check(target)) }
      }
      for await (target, result) in group {
        guard !Task.isCancelled, version == lookupVersion, !completed else { group.cancelAll(); return }
        guard target == tool(target.provider) else { continue }
        tools[target] = result
        suggestInstalledProvider()
      }
    }
  }

  func setExecutable(_ path: String) {
    choseProvider = true
    cli.path = path
  }

  func updateAccess(_ access: SystemAccess) {
    if session.access != access { session.access = access }
    guard stage != .welcome, !completed else { return }
    let granted = stage.permission?.granted(in: access) == true
    if let missing = access.missing {
      let next = Stage(missing)
      guard stage != next else { return }
      cancelConfirmation()
      if stage.permission == nil { restore = stage }
      stage = next
    } else if stage.permission != nil {
      stage = restore
    } else { return }
    permissionVisit &+= 1
    needsRestart = false
    clearFailures()
    if granted { onGranted() }
  }

  private func clearFailures() {
    restartFailed = false
    resetFailed = false
    openFailed = false
  }

  private func refreshAccess() {
    onRecheck()
    // A shared settings session can already have the new permissions.
    updateAccess(session.access)
  }

  // Leaving the step clears needsRestart. Check Again cannot set it during
  // recovery, even if we return to the same permission before the task ends.
  private func stillNeedsRecovery(_ permission: MacPermission) -> Bool {
    updateAccess(session.access)
    return !completed && needsRestart && stage.permission == permission
  }

  func opensSettings(for permission: MacPermission) -> Bool {
    requested.contains(permission) || asked.contains(permission)
  }

  var canRestart: Bool { relaunch != nil && appURL != nil }
  var canReset: Bool { canRestart && resetPermission != nil && needsRestart && stage.permission != nil }
  var recovering: Bool { restarting || resetting }

  var permissionAction: PermissionAction? {
    guard let permission = stage.permission else { return nil }
    guard opensSettings(for: permission) else { return .request(permission) }
    if needsRestart && canRestart && !openFailed && !restartFailed && !resetFailed { return .restart }
    return .settings
  }

  /// The confirmation belongs to one step. A grant can arrive while the alert is up.
  func resetAndRestart(_ permission: MacPermission) {
    guard !completed, !recovering, canReset, stage.permission == permission, let resetPermission else { return }
    refreshAccess()
    guard needsRestart, stage.permission == permission else { return }
    resetting = true
    clearFailures()
    Task {
      guard stillNeedsRecovery(permission) else { resetting = false; return }
      let cleared = await resetPermission(permission)
      let current = stillNeedsRecovery(permission)
      resetting = false
      guard current else { return }
      guard cleared else { resetFailed = true; return }
      requested.remove(permission)
      restart()
    }
  }

  /// Some grants reach only a new process. Reopen this same app on request.
  func restart() {
    guard let relaunch, let appURL, let permission = stage.permission,
          needsRestart, !recovering, !completed else { return }
    refreshAccess()
    guard needsRestart, stage.permission == permission else { return }
    restarting = true
    clearFailures()
    Task {
      defer { restarting = false }
      guard stillNeedsRecovery(permission) else { return }
      let opened = await relaunch(appURL)
      if stillNeedsRecovery(permission) { restartFailed = !opened }
    }
  }

  func recheck() {
    guard !completed, !recovering else { return }
    let visit = permissionVisit
    refreshAccess()
    // A grant and a quick revocation can land back on the same step.
    if visit == permissionVisit, stage.permission != nil { needsRestart = true }
  }

  /// A cancelled native prompt can leave the user here without opening Settings.
  /// Keep a direct route to the pane even when Return now means Quit & Reopen.
  func openSettings(for permission: MacPermission) {
    guard stage.permission == permission, opensSettings(for: permission) else { return }
    requestOrOpenSettings(permission)
  }

  private func requestOrOpenSettings(_ permission: MacPermission) {
    guard !completed, !recovering else { return }
    let visit = permissionVisit
    refreshAccess()
    guard visit == permissionVisit, stage.permission == permission else { return }
    clearFailures()
    let first = requested.insert(permission).inserted
    if first {
      // Also puts Autospeak back in the list if it was removed.
      onRequest(permission)
      if permission == .screen { session.requestRecording() } else { session.requestAccessibility() }
      updateAccess(session.access)
    }
    guard visit == permissionVisit, stage.permission == permission else { return }
    if !first || asked.contains(permission) {
      let opened = openURL(permission.settingsURL)
      updateAccess(session.access)
      guard visit == permissionVisit, stage.permission == permission else { return }
      if !opened { openFailed = true; return }
    } else {
      // A first request still needs an explicit check before suggesting a restart.
      needsRestart = false
    }
    if let appURL { onShowDragGuide(permission, appURL) }
  }

  func back() {
    guard !completed, !recovering, purpose != .repair else { return }
    cancelConfirmation()
    if stage == .apps { stage = .model }
    else { stage = .welcome }
    restore = .model
    needsRestart = false
    clearFailures()
  }

  var checkingChoice: Bool { confirmation != nil }

  func cancelConfirmation() {
    guard let confirmation else { return }
    confirmation.cancel()
    self.confirmation = nil
  }

  private func confirmTool(_ expected: URL) {
    let selected = cli
    let approved = proposal
    let target = tool(selected.provider)
    confirmation = Task { [weak self, checks] in
      let current = await checks.check(target)
      guard !Task.isCancelled, let self else { return }
      self.confirmation = nil
      guard self.stage == .apps, !self.local, self.cli == selected, self.proposal == approved else { return }
      guard current.executable == expected, self.executable(for: selected.provider) == expected else {
        self.tools[target] = current == .timedOut ? .timedOut : nil
        self.stage = .model
        return
      }
      self.refreshAccess()
      guard self.stage == .apps, self.canContinue, self.proposal == approved else { return }
      self.finish()
    }
  }

  private func finish() {
    completed = true
    onFinish(proposal)
  }

  func advance() {
    guard !completed, !recovering, !checkingChoice else { return }
    if stage == .welcome {
      if purpose == .firstRun { onStart() }
      stage = session.access.missing.map(Stage.init) ?? .model
      return
    }
    if let permission = stage.permission {
      if permissionAction == .restart { restart() }
      else { requestOrOpenSettings(permission) }
      return
    }
    let last = stage
    refreshAccess()
    guard last == stage else { return }
    if stage == .apps && purpose != .repair {
      if local && session.local != .ready {
        stage = .model
        return
      }
      if !local {
        guard let expected = executable(for: cli.provider) else { stage = .model; return }
        if canContinue { confirmTool(expected) }
        return
      }
    }
    guard canContinue else { return }
    if stage == .model {
      if !local { choseProvider = true }
      stage = .apps
      return
    }
    guard stage == .apps else { return }
    finish()
  }
}
