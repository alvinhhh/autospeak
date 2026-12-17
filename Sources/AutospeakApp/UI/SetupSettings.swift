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

  private func permission(_ name: String, note: String, granted: Bool, pane: String,
                          request: @escaping () -> Void) -> some View {
    SettingRow(name, granted ? nil : note) {
      if granted {
        Label("Allowed", systemImage: "checkmark.circle").foregroundStyle(Color.autospeakSecondary)
      } else {
        Button("Open Settings") {
          request()
          if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
            NSWorkspace.shared.open(url)
          }
        }
        .accessibilityLabel("Open \(name) settings")
      }
    }
  }

  private var activeModel: String {
    if c.config.usesLocalModel { return "On this Mac · \(LocalModel.name)" }
    return [c.config.provider.title, c.config.providerModel].compactMap { $0 }.joined(separator: " · ")
  }

  private var issue: String? {
    if c.config.usesLocalModel, session.local != .ready { return "The on-device model is unavailable." }
    if executableFound == false {
      return c.config.usesLocalModel ? "Choose a CLI for More Details." : "Choose an installed CLI or download the on-device model."
    }
    return nil
  }

  var body: some View {
    SettingsCard("Mac permissions") {
      permission("Device Control and Data Access",
                 note: "Allow Accessibility to identify the textbox and insert replies you accept.",
                 granted: session.access.accessibility, pane: "Privacy_Accessibility", request: session.requestAccessibility)
      Divider()
      permission("Screen & System Audio Recording",
                 note: "Allow screen access to read the chat and match its textbox. Autospeak doesn’t record audio.",
                 granted: session.access.recording, pane: "Privacy_ScreenCapture", request: session.requestRecording)
    }
    if !ready {
      SettingsHint("Enable Autospeak in both lists. If macOS asks you to quit and reopen the app, do so to finish setup.")
    }
    SettingsCard("Reply model") {
      SettingRow(activeModel, issue) {
        Button("Choose Model…") { session.page = .models }
      }
      if !ready || !c.config.isEnabled {
        Divider()
        SettingsHint(c.config.usesLocalModel
                     ? "More Details sends chat text to \(c.config.provider.title)."
                     : "Automatic replies can send chat text to \(c.config.provider.title) and use your account allowance.")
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
        LabeledContent("CLI requests", value: c.requestCount.formatted()).padding(.vertical, 10)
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
    SettingsCard("In the chat textbox") {
      shortcut("⇥ Tab", "Tab", "Accept the suggestion", "Cut-off replies open in Details for review.")
      Divider()
      shortcut("⌥ ⇥", "Option Tab", "Next suggestion")
      Divider()
      shortcut("esc", "Escape", "Dismiss the suggestion")
      Divider()
      shortcut("⌥ R", "Option R", "Refresh with \(refresh)")
      Divider()
      shortcut("⌥ D", "Option D", "Open or close More Details", "Uses \(c.config.provider.title) for alternatives and questions.")
    }
    SettingsCard("With Details open") {
      shortcut("1 – 5", "Numbers 1 through 5", "Insert a numbered reply", "Focus the chat textbox first. Autospeak never presses Send.")
      Divider()
      SettingsHint("In Discord and Instagram, click a reply to preview it. In Messages, click to insert.")
        .padding(.vertical, 12)
    }
    SettingsCard {
      SettingRow("Visual examples", "Render sample textboxes for Discord, Messages and Instagram.") {
        Button("Show Examples", action: session.demo)
      }
    }
  }
}

struct PrivacySettings: View {
  @ObservedObject var c: AutospeakCoordinator
  @State private var hosts: String?
  @State private var exclusions: String?
  @State private var discordNames: String?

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
        TextField("Other display names", text: list($discordNames, current: c.config.conversation.discordDisplayNames) {
          c.config.conversation.discordDisplayNames = $0
        }, prompt: Text("Other display names, separated by commas"))
        .textFieldStyle(.roundedBorder).accessibilityLabel("Other Discord display names").padding(.vertical, 12)
        SettingsHint("Autospeak checks the name beside User Settings. Add up to 20 server nicknames. Identical names may be mistaken for yours.")
          .padding(.bottom, 12)
      }
    }
    SettingsCard("Excluded titles and URLs") {
      TextField("Excluded titles and URLs", text: list($exclusions, current: c.config.excludedTitleKeywords) {
        c.config.excludedTitleKeywords = $0
      }, axis: .vertical)
      .lineLimit(2...6).textFieldStyle(.roundedBorder).accessibilityLabel("Excluded titles and URLs").padding(.vertical, 12)
      SettingsHint("Separate keywords with commas. Private window detection depends on browser labels.")
        .padding(.bottom, 12)
    }
  }
}
