import AutospeakCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
  @ObservedObject var c: AutospeakCoordinator
  let tracker: AccessibilityTracker
  let capture: ScreenCaptureService
  @ObservedObject private var diagnostics = RuntimeDiagnostics.shared
  @State private var login = "Unchecked"
  @State private var loginCheckGeneration = 0
  @State private var models: [CodexModel] = []
  @State private var localReady = LocalModel.installed
  @State private var downloadTask: Task<Void, Never>?
  @State private var downloadFailed = false
  @State private var customModel = false
  @State private var modelID = ""
  @State private var customWindow = false
  @State private var launchStatus = SMAppService.mainApp.status
  @State private var launchError = false
  @State private var hosts = ""
  @State private var exclusions = ""
  @State private var discordNames = ""

  private let windows = [0, 5, 15, 30, 60, 180, 360, 720, 1440, 4320, 10080]
  private let windowNames = ["Visible only", "5 minutes", "15 minutes", "30 minutes", "1 hour", "3 hours",
                             "6 hours", "12 hours", "24 hours", "3 days", "7 days"]

  private func runLoginCheck() {
    loginCheckGeneration += 1
    let expectedGeneration = loginCheckGeneration
    let snapshotConfig = c.config
    login = "Checking…"
    Task {
      let ok = await CodexBackend(config: snapshotConfig).checkLoginStatus()
      if loginCheckGeneration == expectedGeneration {
        login = ok ? "Signed in" : "Unavailable"
        models = CodexModel.available()
      }
    }
  }

  private var modelChoice: Binding<String> {
    Binding(get: {
      if customModel { return "-custom" }
      guard let selected = c.config.codexModel else { return "" }
      return models.contains { $0.id == selected } ? selected : "-custom"
    }, set: { selected in
      customModel = selected == "-custom"
      if !customModel {
        c.config.codexModel = selected.isEmpty ? nil : selected
        modelID = selected
      }
    })
  }

  private var windowChoice: Binding<Int> {
    Binding(get: {
      let minutes = c.config.conversation.historyMinutes
      return customWindow || !windows.contains(minutes) ? -1 : minutes
    }, set: { selected in
      customWindow = selected == -1
      if !customWindow { c.config.conversation.historyMinutes = selected }
      else if c.config.conversation.historyMinutes == 0 { c.config.conversation.historyMinutes = 60 }
    })
  }

  private func downloadModel() {
    downloadFailed = false
    downloadTask = Task {
      defer { downloadTask = nil }
      do {
        try await LocalModel.download()
        localReady = LocalModel.installed
      } catch {
        localReady = LocalModel.installed
        downloadFailed = !Task.isCancelled && !localReady
      }
    }
  }

  @ViewBuilder private var localSettings: some View {
    if LocalModel.supported || c.config.usesLocalModel {
      Section {
        if localReady || c.config.usesLocalModel {
          Picker("Inline replies", selection: $c.config.usesLocalModel) {
            Text("Codex").tag(false)
            Text("On this Mac").tag(true)
          }.pickerStyle(.segmented)
        }
        if !LocalModel.supported {
          Text("Install the Apple silicon app to use the on-device model.").foregroundStyle(.secondary)
        } else if !localReady {
          if let downloadTask {
            HStack {
              ProgressView().controlSize(.small)
              Text("Downloading \(LocalModel.name)…")
              Spacer()
              Button("Cancel") { downloadTask.cancel() }
            }
          } else {
            Button("Download \(LocalModel.name) for on-device replies (731 MB)") { downloadModel() }
          }
          if downloadFailed {
            Text("Download failed. Check available space and try again.").foregroundStyle(.red).font(.caption)
          }
        } else if c.config.usesLocalModel {
          Picker("Local context", selection: $c.config.fullLocalHistory) {
            Text("Recent and relevant messages").tag(false)
            Text("Full selected history").tag(true)
          }
          Toggle("Use Codex for ⌥R", isOn: $c.config.refreshWithCodex)
          Text(c.config.fullLocalHistory
               ? "Long chats can take over a minute. The newest messages fit first. More Details uses Codex."
               : "\(LocalModel.name) uses up to six earlier messages for context. More Details uses Codex.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }

  private var suggestions: some View {
    Form {
      localSettings
      Section {
        Picker("Codex model", selection: modelChoice) {
          Text("Codex default").tag("")
          ForEach(models) { model in Text(model.name).tag(model.id) }
          Divider()
          Text("Custom…").tag("-custom")
        }
        if modelChoice.wrappedValue == "-custom" {
          HStack {
            TextField("Model ID", text: $modelID)
              .onSubmit { if CodexModel.isValidID(modelID) { c.config.codexModel = modelID } }
            Button("Apply") { c.config.codexModel = modelID }
              .disabled(!CodexModel.isValidID(modelID) || modelID == c.config.codexModel)
          }
          if modelID != c.config.codexModel {
            Text("In use until you apply a valid ID · \(c.config.codexModel ?? "Codex default")")
              .foregroundStyle(.secondary).font(.caption)
          }
        }
        let speeds = models.first { $0.id == c.config.codexModel }?.speeds ?? [.standard, .fast]
        Picker("Codex inline speed", selection: $c.config.inlineSpeed) {
          ForEach(speeds, id: \.self) { speed in Text(speed.title).tag(speed) }
          if !speeds.contains(c.config.inlineSpeed) {
            Text("\(c.config.inlineSpeed.title) (unavailable)").tag(c.config.inlineSpeed)
          }
        }
        .pickerStyle(.segmented)
        .disabled(speeds.count == 1 && c.config.inlineSpeed == .standard)
        Text(speeds.count == 1
             ? "Only Standard is available for this model."
             : "Faster speeds use more of your plan allowance. More Details stays on Standard.")
          .font(.caption).foregroundStyle(.secondary)
        Picker("Reply style", selection: $c.config.personaStyle) {
          ForEach(ReplyPersonaStyle.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }
        Toggle("Match my messages", isOn: $c.config.conversation.matchMyStyle)
        if c.config.conversation.matchMyStyle {
          Text("Uses your messages for style. After you send, replies pause until someone else posts.")
            .font(.caption).foregroundStyle(.secondary)
        }
        if c.config.personaStyle == .custom {
          TextField("Style instructions", text: $c.config.customStylePrompt, axis: .vertical).lineLimit(1...3)
          Text("Saved on this Mac and included in requests.").font(.caption).foregroundStyle(.secondary)
        }
      }
      Section {
        Toggle("Suggest automatically", isOn: $c.config.conversation.automaticSuggestions)
        if c.config.conversation.automaticSuggestions {
          Toggle("Prepare recent replies", isOn: $c.config.conversation.prepareRecentReplies)
          if c.config.conversation.prepareRecentReplies {
            Text(c.config.usesLocalModel
                 ? "After you switch apps, this Mac can prepare replies from an open chat’s last verified messages. Replies stay in memory for up to five minutes across eight chats."
                 : "A Codex request already in progress can finish after you switch apps. Replies stay in memory for up to five minutes across eight chats.")
              .font(.caption).foregroundStyle(.secondary)
          }
          Toggle("Instant suggestions", isOn: $c.config.conversation.instantSuggestions)
            .disabled(c.config.personaStyle == .custom)
          Text(c.config.personaStyle == .custom
               ? "Custom style uses the selected model for new replies."
               : "Common replies and endings can appear on device. Other requests use the selected model. ⌥R always asks the model.")
            .font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Continue while typing", isOn: $c.config.conversation.continueWhileTyping)
        Text("When enabled, Autospeak can send a single-line draft to the model. Tab adds only the suggested ending.")
          .font(.caption).foregroundStyle(.secondary)
        if c.config.conversation.automaticSuggestions {
          if c.config.usesLocalModel {
            secondsPicker("Empty textbox pause", $c.config.conversation.localEmptyDelay, [0, 0.15, 0.4, 0.8, 1.2, 2, 3])
            secondsPicker("Typing pause", $c.config.conversation.localTypingDelay, [0.15, 0.4, 0.8, 1.2, 2, 3])
          } else if c.config.conversation.instantSuggestions && c.config.personaStyle != .custom {
            secondsPicker("Empty textbox pause", $c.config.conversation.emptyEditorDelay, [0, 0.15, 0.4, 0.8, 1.2, 2, 3])
            secondsPicker("Typing pause", $c.config.debounceSeconds, [0.15, 0.4, 0.8, 1.2, 2, 3])
          } else {
            secondsPicker("Pause before model requests", $c.config.debounceSeconds, [0.15, 0.4, 0.8, 1.2, 2, 3])
          }
          if !c.config.usesLocalModel {
            secondsPicker("Minimum time between Codex requests", $c.config.minimumRequestIntervalSeconds, [2, 3, 5, 10, 15, 30, 60, 120])
          }
        } else {
          Text("Press ⌥R in a chat to request a suggestion.").font(.caption).foregroundStyle(.secondary)
        }
      }
      Section {
        LabeledContent("Codex requests", value: "\(c.requestCount)")
        LabeledContent("On-device model requests", value: "\(c.localModelRequestCount)")
        LabeledContent("Cached and instant suggestions", value: "\(c.localSuggestionCount)")
        if c.config.conversation.prepareRecentReplies {
          LabeledContent("Prepared replies reused", value: "\(c.preparedReplyCount)")
        }
      }
    }
  }

  private func secondsPicker(_ name: String, _ value: Binding<TimeInterval>, _ options: [TimeInterval]) -> some View {
    Picker(name, selection: value) {
      ForEach(Array(Set(options + [value.wrappedValue])).sorted(), id: \.self) { n in
        Text("\(n.formatted()) s").tag(n)
      }
    }
  }

  private var history: some View {
    Form {
      Section {
        Picker("Message history", selection: windowChoice) {
          ForEach(windows.indices, id: \.self) { i in Text(windowNames[i]).tag(windows[i]) }
          Divider()
          Text("Custom…").tag(-1)
        }
        if windowChoice.wrappedValue == -1 {
          HStack {
            TextField("Minutes", value: Binding(
              get: { c.config.conversation.historyMinutes },
              set: { c.config.conversation.historyMinutes = max(1, min(10_080, $0)) }
            ), format: .number)
            Stepper("Minutes", value: $c.config.conversation.historyMinutes, in: 1...10_080).labelsHidden()
          }
        }
        Picker("Text limit per request", selection: $c.config.conversation.contextCharacters) {
          ForEach([4_000, 8_000, 16_000, 32_000, 64_000], id: \.self) { n in
            Text("\(n.formatted()) characters").tag(n)
          }
        }
        if c.config.conversation.historyMinutes > 0 {
          Toggle("Include visible messages without timestamps", isOn: $c.config.conversation.includeUndatedVisible)
        }
        secondsPicker("Check for changes", $c.config.conversation.refreshSeconds, [0.75, 1.5, 3, 5, 10, 30])
      } footer: {
        Text("Autospeak reads up to 512 loaded rows from the active chat, newest messages first. Missing timestamps use the time first seen. Apps may load only part of a thread.")
      }
      Section {
        Toggle("Include incoming messages as an image in More Details", isOn: $c.config.attachScreenshotForDetails)
          .disabled(c.config.conversation.historyMinutes != 0)
      } footer: {
        Text(c.config.conversation.historyMinutes == 0
             ? "Only identified incoming areas are included. If the chat moves, Autospeak uses text alone. Text recognition may miss sensitive details."
             : "Select Visible only to allow screenshots. An image could include older messages.")
      }
    }
  }

  private var privacy: some View {
    Form {
      Section("Apps") {
        ForEach([SupportedChatApp.messages, .discord, .instagram, .genericBrowserChat], id: \.self) { app in
          Toggle(app == .instagram ? "Instagram Direct in browser" : app.displayName, isOn: Binding(
            get: { c.config.enabledApps.contains(app) },
            set: {
              if $0 { c.config.enabledApps.insert(app) } else { c.config.enabledApps.remove(app) }
            }))
        }
        if c.config.enabledApps.contains(.genericBrowserChat) {
          TextField("Additional HTTPS hosts", text: $hosts)
            .onChange(of: hosts) { _, value in
              let list = Self.commaList(value.lowercased())
              let selected = Set(list)
              if selected != c.config.allowedBrowserChatHosts { c.config.allowedBrowserChatHosts = selected }
            }
        }
      }
      if c.config.enabledApps.contains(.discord) {
        Section {
          TextField("Other display names", text: $discordNames)
            .onChange(of: discordNames) { _, value in
              let names = Array(Self.commaList(value).prefix(20))
              if names != c.config.conversation.discordDisplayNames { c.config.conversation.discordDisplayNames = names }
            }
        } header: {
          Text("Discord")
        } footer: {
          Text("Autospeak matches the name by User Settings. Add server nicknames separated by commas. Identical names can be mistaken for yours.")
        }
      }
      Section("Exclusions") {
        TextField("Title or URL contains", text: $exclusions, axis: .vertical)
          .lineLimit(2...5)
          .onChange(of: exclusions) { _, value in
            let list = Self.commaList(value)
            if list != c.config.excludedTitleKeywords { c.config.excludedTitleKeywords = list }
          }
        Text("Separate keywords with commas. Private window detection depends on browser labels.")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private static func commaList(_ value: String) -> [String] {
    value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
  }

  private var system: some View {
    Form {
      Section {
        Toggle("Open at login", isOn: Binding(
          get: { launchStatus == .enabled || launchStatus == .requiresApproval },
          set: { on in
            do {
              if on { try SMAppService.mainApp.register() }
              else { try SMAppService.mainApp.unregister() }
              launchError = false
            } catch { launchError = true }
            launchStatus = SMAppService.mainApp.status
          }))
        if launchStatus == .requiresApproval || launchError {
          Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
        }
      }
      Section("Codex") {
        HStack {
          Text(login)
          Spacer()
          Button("Check Login") { runLoginCheck() }
        }
        TextField("Executable", text: Binding(
          get: { c.config.codexExecutablePath ?? "" },
          set: { c.config.codexExecutablePath = $0.isEmpty ? nil : $0 }), prompt: Text("Auto-detect"))
      }
      Section("Permissions") {
        permission("Device Control and Data Access", granted: AXIsProcessTrusted(), pane: "Privacy_Accessibility") {
          tracker.requestAccessibilityPermissionIfNeeded()
        }
        permission("Screen Recording", granted: capture.hasScreenRecordingPermission(), pane: "Privacy_ScreenCapture") {
          capture.requestScreenRecordingPermission()
        }
      }
      if let reason = diagnostics.lastIssue {
        Section("Last diagnostic") { Text(reason) }
      }
    }
  }

  private func permission(_ name: String, granted: Bool, pane: String, request: @escaping () -> Void) -> some View {
    HStack {
      Text(name)
      Spacer()
      if granted { Label("Granted", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
      else {
        Button("Request") {
          request()
          if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
            NSWorkspace.shared.open(url)
          }
        }
      }
    }
  }

  var body: some View {
    TabView {
      suggestions.tabItem { Label("Suggestions", systemImage: "text.bubble") }
      history.tabItem { Label("History", systemImage: "clock") }
      privacy.tabItem { Label("Apps & Privacy", systemImage: "hand.raised") }
      system.tabItem { Label("System", systemImage: "gearshape") }
    }
    .formStyle(.grouped)
    .frame(width: 570, height: 550)
    .task {
      modelID = c.config.codexModel ?? ""
      hosts = c.config.allowedBrowserChatHosts.sorted().joined(separator: ", ")
      exclusions = c.config.excludedTitleKeywords.joined(separator: ", ")
      discordNames = c.config.conversation.discordDisplayNames.joined(separator: ", ")
      models = CodexModel.available()
      if login == "Unchecked" { runLoginCheck() }
    }
    .onChange(of: c.config.codexExecutablePath) { _, _ in
      loginCheckGeneration += 1
      login = "Unchecked"
    }
  }
}
