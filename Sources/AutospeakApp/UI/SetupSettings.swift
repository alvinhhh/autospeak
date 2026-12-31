import AutospeakCore
import ServiceManagement
import SwiftUI

struct SetupSettings: View {
  @ObservedObject var c: AutospeakCoordinator
  @ObservedObject var session: SettingsSession
  @ObservedObject private var diagnostics = RuntimeDiagnostics.shared
  @State private var launchStatus = SMAppService.Status.notRegistered
  @State private var launchError = false
  @State private var executableFound: Bool?
  private var ready: Bool { session.access.ready }

  private var launch: Binding<Bool> {
    Binding(get: { launchStatus == .enabled || launchStatus == .requiresApproval }, set: { on in
      do {
        if on { try SMAppService.mainApp.register() }
        else { try SMAppService.mainApp.unregister() }
        launchError = false
      } catch { launchError = true }
      launchStatus = SMAppService.mainApp.status
    })
  }

  private func permission(_ permission: MacPermission, note: String, request: @escaping () -> Void) -> some View {
    let granted = permission.granted(in: session.access)
    return SettingRow(permission.name, granted ? nil : note) {
      if granted {
        Label("Allowed", systemImage: "checkmark.circle").foregroundStyle(Color.autospeakSecondary)
      } else {
        Button("Open Settings") {
          request()
          if NSWorkspace.shared.open(permission.settingsURL) {
            session.showPermissionGuide(permission)
          }
        }
        .accessibilityLabel("Open \(permission.name) settings")
      }
    }
  }

  private var activeModel: String {
    let local = c.config.conversation.automaticSuggestions ? c.config.usesLocalModel : c.config.refreshesOnDevice
    if local { return "On this Mac · \(LocalModel.name)" }
    return [c.config.provider.title, c.config.providerModel].compactMap { $0 }.joined(separator: " · ")
  }

  private var issue: String? {
    if session.local != .ready {
      if c.config.usesLocalModel && c.config.conversation.automaticSuggestions { return "Local model unavailable." }
      if c.config.refreshesOnDevice { return "Refresh (⌥R) needs the local model." }
    }
    if executableFound == false {
      return c.config.usesToolForInlineReplies ? "Select an installed tool or download the local model."
        : "Choose a command-line tool for More Details."
    }
    return nil
  }

  var body: some View {
    SettingsCard("Mac permissions") {
      permission(.screen, note: "Read the active chat window without recording audio.",
                 request: session.requestRecording)
      Divider()
      permission(.accessibility, note: "Find the message field and insert replies.",
                 request: session.requestAccessibility)
      Divider()
      SettingRow("Setup assistant") {
        Button("Run Setup…", action: session.setup)
      }
    }
    if !ready {
      SettingsHint("If the switch is already on, run setup to check or reset access.")
    }
    SettingsCard("Reply model") {
      SettingRow(activeModel, issue) {
        Button("Choose Model…") { session.page = .models }
      }
      if !ready || !c.config.isEnabled {
        Divider()
        SettingsHint(c.config.usesToolForInlineReplies
                     ? "Requests to \(c.config.provider.title) include chat text and may count toward your plan."
                     : "More Details sends chat text to \(c.config.provider.title).")
          .padding(.vertical, 12)
      }
    }
    .task(id: [c.config.provider.rawValue, c.config.providerExecutable ?? ""]) {
      let provider = c.config.provider
      let path = c.config.providerExecutable
      let exists = await Task.detached(priority: .utility) { provider.executable(custom: path) != nil }.value
      if !Task.isCancelled { executableFound = exists }
    }
    if !c.config.isEnabled {
      HStack {
        Button("Enable Autospeak") {
          c.config.isEnabled = true
          session.page = .suggestions
        }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!ready)
        Button("View Shortcuts") { session.page = .shortcuts }
      }
    }
    SettingsCard("Startup") {
      SettingSwitch("Open at login", value: launch)
      if launchStatus == .requiresApproval || launchError {
        Divider()
        SettingRow("Allow Autospeak to open at login") {
          Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
        }
      }
    }
    .onAppear { if Bundle.main.bundleIdentifier == "com.alvin.autospeak" { launchStatus = SMAppService.mainApp.status } }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      if Bundle.main.bundleIdentifier == "com.alvin.autospeak" { launchStatus = SMAppService.mainApp.status }
    }
    if let reason = diagnostics.lastIssue {
      SettingsCard("Last diagnostic") { Text(reason).textSelection(.enabled).padding(.vertical, 12) }
    }
    if c.config.isEnabled && ready {
      SettingsCard("This session") {
        LabeledContent("Command-line requests", value: c.requestCount.formatted()).padding(.vertical, 10)
        Divider()
        LabeledContent("On-device requests", value: c.localModelRequestCount.formatted()).padding(.vertical, 10)
        Divider()
        LabeledContent("Cached and instant suggestions", value: c.localSuggestionCount.formatted()).padding(.vertical, 10)
        if c.config.conversation.prepareRecentReplies || c.preparedReplyCount > 0 {
          Divider()
          LabeledContent("Prepared replies reused", value: c.preparedReplyCount.formatted()).padding(.vertical, 10)
        }
      }
    }
    if Bundle.main.bundleIdentifier == "com.alvin.autospeak",
       let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
       let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
      SettingsHint("Autospeak \(version) (\(build))")
    }
  }
}

struct ShortcutSettings: View {
  @ObservedObject var c: AutospeakCoordinator
  @ObservedObject var session: SettingsSession
  private var refresh: String { c.config.refreshesOnDevice ? "this Mac" : c.config.provider.title }

  private func shortcut(_ key: String, _ label: String, _ title: String, _ note: String? = nil) -> some View {
    SettingRow(title, note) { KeyLabel(key: key).accessibilityLabel(label) }
      .accessibilityElement(children: .combine)
  }

  var body: some View {
    SettingsCard("In chat") {
      shortcut("⇥ Tab", "Tab", "Insert suggestion", "Long replies open in More Details first.")
      Divider()
      shortcut("⌥ ⇥", "Option Tab", "Next suggestion")
      Divider()
      shortcut("esc", "Escape", "Dismiss suggestion")
      Divider()
      shortcut("⌥ R", "Option R", "Refresh with \(refresh)")
      Divider()
      shortcut("⌥ D", "Option D", "Open or close More Details", "Uses \(c.config.provider.title) for alternatives and questions.")
    }
    SettingsCard("With More Details open") {
      shortcut("1 – 5", "Numbers 1 through 5", "Insert a numbered reply", "Focus the message field first.")
      Divider()
      SettingsHint("Clicking a reply inserts it in Messages and previews it in Discord and Instagram.")
        .padding(.vertical, 12)
    }
    SettingsCard {
      SettingRow("Discord, Messages and Instagram") {
        Button("Show Examples", action: session.demo)
      }
    }
  }
}

struct PrivacySettings: View {
  @ObservedObject var c: AutospeakCoordinator
  @State private var hosts: String?
  @State private var exclusions: String?

  static func commaList(_ value: String) -> [String] {
    value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
  }

  /// Preserve the exact text while editing, including trailing commas. Merely
  /// opening this pane must never rewrite existing names or exclusions.
  private func list(_ editing: Binding<String?>, current: [String],
                    change: @escaping ([String]) -> Void) -> Binding<String> {
    Binding(get: { editing.wrappedValue ?? current.joined(separator: ", ") }, set: { value in
      editing.wrappedValue = value
      let parsed = Self.commaList(value)
      if parsed != current { change(parsed) }
    })
  }

  private func enabled(_ app: SupportedChatApp) -> Binding<Bool> {
    Binding(get: { c.config.enabledApps.contains(app) }, set: { enabled in
      if enabled { c.config.enabledApps.insert(app) } else { c.config.enabledApps.remove(app) }
    })
  }

  var body: some View {
    SettingsCard("Supported apps") {
      SettingSwitch("Messages", value: enabled(.messages))
      Divider()
      SettingSwitch("Discord", value: enabled(.discord))
      Divider()
      SettingSwitch("Instagram Direct in a browser", value: enabled(.instagram))
      Divider()
      SettingSwitch("Other chat websites", value: enabled(.genericBrowserChat))
      if c.config.enabledApps.contains(.genericBrowserChat) {
        TextField("Allowed HTTPS hosts", text: list($hosts, current: c.config.allowedBrowserChatHosts.sorted()) {
          c.config.allowedBrowserChatHosts = Set($0.map { $0.lowercased() })
        }, axis: .vertical).lineLimit(2...4).textFieldStyle(.roundedBorder).accessibilityLabel("Allowed HTTPS hosts")
        SettingsHint("Enter exact host names, separated by commas.").padding(.vertical, 10)
      }
    }
    if c.config.enabledApps.contains(.discord) {
      SettingsCard("Discord nicknames") {
        DiscordNicknameList(preferences: $c.config.conversation)
      }
    }
    SettingsCard("Excluded titles and URLs") {
      SettingsHint("Separate keywords with commas. Some browsers don’t identify private windows.")
        .padding(.top, 12)
      TextField("Excluded titles and URLs", text: list($exclusions, current: c.config.excludedTitleKeywords) {
        c.config.excludedTitleKeywords = $0
      }, axis: .vertical)
      .lineLimit(2...6).textFieldStyle(.roundedBorder).accessibilityLabel("Excluded titles and URLs").padding(.vertical, 12)
    }
  }
}

struct DiscordNicknameEntry {
  static let maximumCount = 20
  static let maximumLength = 80

  enum Issue: Equatable {
    case empty, surroundingWhitespace, controlCharacters, tooLong, invalidServer, duplicate, limitReached

    var message: String {
      switch self {
      case .empty: "Enter a server nickname."
      case .surroundingWhitespace: "Remove spaces at the start or end."
      case .controlCharacters: "Use a nickname without line breaks or control characters."
      case .tooLong: "Use 80 characters or fewer."
      case .invalidServer: "Enter a Discord channel link or a numeric server ID."
      case .duplicate: "This nickname is already added."
      case .limitReached: "Remove a nickname before adding another (20 maximum)."
      }
    }
  }

  var text = ""
  var server = ""
  private(set) var attemptedAdd = false

  func issue(in preferences: ConversationPreferences) -> Issue? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .empty }
    if text != trimmed { return .surroundingWhitespace }
    if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) {
      return .controlCharacters
    }
    if text.count > Self.maximumLength { return .tooLong }
    let scoped = preferences.discordServerNames
    if preferences.discordDisplayNames.contains(text) { return .duplicate }
    if !server.isEmpty {
      guard let id = DiscordServer.fromInput(server) else { return .invalidServer }
      if scoped[id]?.contains(text) == true { return .duplicate }
    } else if scoped.values.contains(where: { $0.contains(text) }) {
      return .duplicate
    }
    if Self.count(in: preferences) >= Self.maximumCount { return .limitReached }
    return nil
  }

  static func count(in preferences: ConversationPreferences) -> Int {
    preferences.discordServerNames.values.reduce(preferences.discordDisplayNames.count) { $0 + $1.count }
  }

  mutating func add(to preferences: inout ConversationPreferences) -> Bool {
    attemptedAdd = true
    guard issue(in: preferences) == nil else { return false }
    if server.isEmpty {
      preferences.discordDisplayNames.append(text)
    } else {
      guard let id = DiscordServer.fromInput(server) else { return false }
      preferences.discordServerNames[id, default: []].append(text)
      // Keep the selected server for the next entry, without retaining the URL.
      server = id
    }
    text = ""
    attemptedAdd = false
    return true
  }

  static func remove(_ name: String, at index: Int, server: String?, from preferences: inout ConversationPreferences) {
    var names = server.map { preferences.discordServerNames[$0] ?? [] } ?? preferences.discordDisplayNames
    guard names.indices.contains(index), names[index] == name else { return }
    names.remove(at: index)
    if let server {
      preferences.discordServerNames[server] = names.isEmpty ? nil : names
    } else {
      preferences.discordDisplayNames = names
    }
  }
}

struct DiscordNicknameList: View {
  @Binding var preferences: ConversationPreferences
  @State private var entry = DiscordNicknameEntry()
  @FocusState private var editing: Bool

  private func add() {
    var updated = preferences
    if entry.add(to: &updated) { preferences = updated }
    editing = true
  }

  private func rows(_ names: [String], server: String? = nil) -> some View {
    ForEach(Array(names.enumerated()), id: \.offset) { index, name in
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: name).fixedSize(horizontal: false, vertical: true)
          Text(server.map { "Server \($0)" } ?? "All of Discord").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        Button {
          DiscordNicknameEntry.remove(name, at: index, server: server, from: &preferences)
        } label: {
          Image(systemName: "minus.circle").frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Remove Discord nickname \(name)" + (server.map { " from server \($0)" } ?? ""))
        .help("Remove nickname")
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      SettingsHint("Autospeak treats exact matches as your messages. Paste a channel link to limit a nickname to one server.")
      TextField("Server nickname", text: $entry.text)
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel("Discord server nickname")
        .focused($editing)
        .onSubmit(add)
      HStack(spacing: 8) {
        TextField("Channel link or server ID (optional)", text: $entry.server)
          .textFieldStyle(.roundedBorder)
          .accessibilityLabel("Channel link or server ID (optional)")
          .onSubmit(add)
        Button("Add", action: add).accessibilityLabel("Add Discord nickname")
      }
      if let issue = entry.issue(in: preferences), !entry.text.isEmpty || entry.attemptedAdd {
        Text(issue.message).font(.callout).foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      } else if !entry.text.isEmpty && entry.server.isEmpty {
        SettingsHint("This nickname will match across Discord.")
      } else if DiscordNicknameEntry.count(in: preferences) >= DiscordNicknameEntry.maximumCount {
        SettingsHint(DiscordNicknameEntry.Issue.limitReached.message)
      }
      rows(preferences.discordDisplayNames)
      ForEach(preferences.discordServerNames.keys.sorted(), id: \.self) { server in
        rows(preferences.discordServerNames[server] ?? [], server: server)
      }
    }
    .padding(.vertical, 12)
  }
}
