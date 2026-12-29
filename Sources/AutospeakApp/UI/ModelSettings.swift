import AutospeakCore
import SwiftUI

/// Prepare edits separately. Applying a provider, path and model must publish a
/// single configuration so a half-entered model never handles a real chat.
struct CLISelection: Equatable {
  var provider: ReplyProvider
  var model: String
  var path: String
  var custom: Bool
  var speed: CodexSpeed

  init(_ config: AutospeakConfig, models: [CodexModel]) {
    provider = config.provider
    model = config.providerModel ?? ""
    path = config.providerExecutable ?? ""
    custom = config.provider == .codex && config.providerModel != nil &&
      !models.contains(where: { $0.id == config.providerModel })
    speed = config.inlineSpeed
  }

  var valid: Bool { (!custom || !model.isEmpty) && provider.acceptsModel(model) }
  var customPath: String? { path.isEmpty ? nil : path }

  func speeds(in models: [CodexModel]) -> [CodexSpeed] {
    models.first { $0.id == model }?.speeds ?? [.standard, .fast]
  }

  // Only inline Codex requests set a service tier. Details always uses Standard.
  private func usesSpeed(in config: AutospeakConfig) -> Bool {
    provider == .codex && config.usesToolForInlineReplies
  }

  func speedLabel(for config: AutospeakConfig) -> String? {
    guard usesSpeed(in: config) else { return nil }
    return config.usesLocalModel || !config.conversation.automaticSuggestions
      ? "Refresh speed (⌥R)" : "Codex reply speed"
  }

  func canApply(in models: [CodexModel], for config: AutospeakConfig) -> Bool {
    valid && (!usesSpeed(in: config) || speeds(in: models).contains(speed))
  }

  func applyingTool(to current: AutospeakConfig) -> AutospeakConfig {
    var result = current
    result.provider = provider
    result.providerModel = model.isEmpty ? nil : model
    result.providerExecutable = customPath
    return result
  }

  func applying(to current: AutospeakConfig) -> AutospeakConfig {
    var result = applyingTool(to: current)
    if usesSpeed(in: current) { result.inlineSpeed = speed }
    return result
  }

  mutating func changeModel(_ value: String, config: AutospeakConfig) {
    let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard model != id else { return }
    model = id
    var target = config
    target.codexModel = id.isEmpty ? nil : id
    speed = target.inlineSpeed
  }
}

struct ModelProgress: View {
  @ObservedObject var session: SettingsSession
  var body: some View {
    HStack(spacing: 10) {
      if case .downloading(let percent) = session.downloadProgress {
        ProgressView(value: Double(percent), total: 100)
          .progressViewStyle(.linear)
          .frame(minWidth: 60, maxWidth: 120)
          .accessibilityLabel("Downloading model")
        Text("\(percent)%").monospacedDigit().accessibilityHidden(true)
      } else {
        ProgressView().controlSize(.small)
        Text("Verifying…")
      }
      Button("Cancel") { session.downloadTask?.cancel() }.accessibilityLabel("Cancel model transfer")
    }
  }
}

struct ModelSettings: View {
  @ObservedObject var c: AutospeakCoordinator
  @ObservedObject var session: SettingsSession
  @State private var pathShown = false
  @State private var availability: ExecutableChecks.Result = .missing
  private var found: URL? { availability.executable }
  @State private var resolved: Lookup?
  @State private var lookupRevision = 0

  private struct Lookup: Equatable {
    let provider: ReplyProvider
    let path: String?
    let revision: Int
  }

  private var selection: CLISelection { session.selection }
  private var lookup: Lookup {
    Lookup(provider: selection.provider, path: selection.customPath, revision: lookupRevision)
  }
  private var proposed: AutospeakConfig { selection.applying(to: c.config) }
  private var changed: Bool { proposed != c.config }
  private var ready: Bool { resolved == lookup && found != nil && selection.canApply(in: session.models, for: c.config) }
  private var canUseLocal: Bool { session.local == .ready }
  private var providerName: String { c.config.provider.title }
  private var showsSignIn: Bool {
    ready && !changed && (selection.provider == .codex || selection.provider == .claude)
  }

  private var provider: Binding<ReplyProvider> {
    Binding(get: { selection.provider }, set: { next in
      var config = c.config
      config.provider = next
      session.selection = CLISelection(config, models: session.models)
      pathShown = false
      session.resetCheck()
    })
  }

  private var codexID: Binding<String> {
    Binding(get: { selection.custom ? "-custom" : selection.model }, set: { value in
      session.selection.custom = value == "-custom"
      session.selection.changeModel(value == "-custom" ? "" : value, config: c.config)
    })
  }

  private var model: Binding<String> {
    Binding(get: { selection.model }, set: { id in
      session.selection.changeModel(id, config: c.config)
    })
  }

  private var speeds: [CodexSpeed] { selection.speeds(in: session.models) }

  private var speedNote: String {
    if !speeds.contains(selection.speed) { return "Choose an available speed before applying changes." }
    if speeds.count == 1 { return "This model supports Standard only." }
    if !session.models.contains(where: { $0.id == selection.model }) {
      return "Fast may be unavailable or use more of your plan. More Details uses Standard."
    }
    return "Faster replies can use more of your plan. More Details uses Standard."
  }

  private var signIn: some View {
    HStack(spacing: 8) {
      if session.check != .unchecked {
        Text(session.check.rawValue).foregroundStyle(Color.autospeakSecondary).font(.callout)
      }
      if session.check != .checking {
        Button("Check Sign-In") { session.checkSignIn(c.config) }
      }
    }
  }

  @ViewBuilder private var providerSettings: some View {
    SettingsCard("Model provider") {
      SettingRow("Command-line tool") {
        Picker("Command-line tool", selection: provider) {
          ForEach(ReplyProvider.allCases, id: \.self) { p in Text(p.title).tag(p) }
        }.labelsHidden().frame(width: 208, alignment: .trailing)
      }
      Divider()
      if selection.provider == .codex {
        SettingRow("Model") {
          Picker("Codex model", selection: codexID) {
            Text("Codex default").tag("")
            ForEach(session.models) { model in Text(model.name).tag(model.id) }
            Divider()
            Text("Custom…").tag("-custom")
          }.labelsHidden().frame(width: 208, alignment: .trailing)
        }
      }
      if selection.provider != .codex || selection.custom {
        SettingRow(selection.provider.requiresModel || selection.custom ? "Model ID" : "Model ID (optional)") {
          TextField("Model ID", text: model, prompt: Text(selection.custom ? "Model ID" : selection.provider.modelHint))
            .labelsHidden().frame(width: 245).textFieldStyle(.roundedBorder).accessibilityLabel("Model ID")
        }
      }
      if !selection.valid {
        SettingsHint(selection.model.isEmpty ? "Enter a model ID." : "Use a model ID without spaces or command flags.")
          .padding(.bottom, 10)
      }
      if let label = selection.speedLabel(for: c.config) {
        Divider()
        SettingRow(label) {
          Picker(label, selection: $session.selection.speed) {
            ForEach(speeds, id: \.self) { speed in Text(speed.title).tag(speed) }
            if !speeds.contains(selection.speed) {
              Text("\(selection.speed.title) unavailable").tag(selection.speed).disabled(true)
            }
          }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 257, alignment: .trailing)
            .disabled(speeds.count == 1 && selection.speed == .standard)
        }
        SettingsHint(speedNote)
          .padding(.bottom, 12)
      }
      Divider()
      HStack(spacing: 8) {
        Button {
          pathShown.toggle()
        } label: {
          HStack(spacing: 7) {
            Image(systemName: pathShown ? "chevron.down" : "chevron.right")
              .frame(width: 10).font(.caption).accessibilityHidden(true)
            Text("Executable")
          }
        }.buttonStyle(.plain).accessibilityValue(pathShown ? "Expanded" : "Collapsed")
        if resolved == lookup {
          Label(found == nil ? "Unavailable" : "Found", systemImage: found == nil ? "exclamationmark.circle" : "checkmark.circle")
            .foregroundStyle(Color.autospeakSecondary).font(.callout)
        } else {
          ProgressView().controlSize(.small).accessibilityLabel("Checking executable")
        }
        Spacer(minLength: 0)
        if resolved == lookup, found == nil {
          Button("Check Again") {
            session.resetCheck()
            lookupRevision &+= 1
          }
          .keyboardShortcut("r", modifiers: .command)
          .accessibilityIdentifier("models.executable.checkAgain")
          .help("Check for the installed \(selection.provider.command) executable")
        }
        if showsSignIn {
          signIn
        }
      }.padding(.vertical, 12)
      if showsSignIn, session.check == .unavailable {
        SettingsHint("Sign in with \(selection.provider.title), then select Check Sign-In.")
          .padding(.bottom, 12)
      }
      if pathShown {
        HStack {
          TextField("Executable path", text: $session.selection.path, prompt: Text("Auto-detect \(selection.provider.command)"))
            .textFieldStyle(.roundedBorder).labelsHidden().accessibilityLabel("Executable path")
          Button("Choose…") { chooseExecutable() }
          if selection.customPath != nil { Button("Reset") { session.selection.path = "" } }
        }
        if let found, resolved == lookup {
          Text(found.path).font(.caption).foregroundStyle(Color.autospeakSecondary).textSelection(.enabled)
            .lineLimit(2).truncationMode(.middle).padding(.vertical, 10)
        } else if resolved == lookup {
          SettingsHint(availability.hint(for: selection.provider))
            .padding(.vertical, 10)
        }
      }
      if changed || selection.custom && !selection.valid {
        Divider()
        HStack {
          SettingsHint("Active model · \(providerName) · \(c.config.providerModel ?? "Default")")
          Spacer()
          Button("Cancel") {
            session.selection = CLISelection(c.config, models: session.models)
            session.resetCheck()
          }
          Button("Apply") { apply() }
            .buttonStyle(.borderedProminent).disabled(!ready || !changed)
        }.padding(.vertical, 12)
      }
    }
    .task(id: lookup) {
      let target = lookup
      session.resetCheck()
      let result = await ExecutableChecks.shared.check(.init(provider: target.provider, path: target.path))
      guard !Task.isCancelled, target == lookup else { return }
      availability = result
      if result.executable == nil { pathShown = true }
      resolved = target
      if result.executable != nil, !changed { c.providerVerified(c.config, signedIn: false) }
    }
  }

  private func chooseExecutable() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.showsHiddenFiles = true
    panel.prompt = "Choose"
    if panel.runModal() == .OK, let url = panel.url { session.selection.path = url.path }
  }

  private func apply() {
    guard ready else { return }
    c.config = proposed
    session.selection = CLISelection(c.config, models: session.models)
    session.resetCheck()
  }

  @ViewBuilder private func destination(_ name: String, onDevice: Binding<Bool>) -> some View {
    if canUseLocal {
      Picker(name, selection: onDevice) {
        Text(providerName).tag(false)
        Text("On this Mac").tag(true)
      }.labelsHidden().pickerStyle(.segmented).frame(width: 232, alignment: .trailing)
    } else if onDevice.wrappedValue {
      Text("On this Mac · Unavailable").foregroundStyle(Color.autospeakSecondary)
      Button("Use \(providerName)") { onDevice.wrappedValue = false }
        .accessibilityLabel("Use \(providerName) for \(name)")
    } else {
      Text(providerName)
    }
  }

  @ViewBuilder private var routing: some View {
    SettingsCard("Replies") {
      SettingRow("Inline replies") {
        destination("Inline replies", onDevice: Binding(
          get: { c.config.usesLocalModel }, set: { c.config.setInlineRoute(onDevice: $0) }))
      }
      Divider()
      SettingRow("Refresh (⌥R)") {
        destination("Refresh with Option R", onDevice: $c.config.refreshesOnDevice)
      }
      Divider()
      SettingRow("More Details (⌥D)") { Text(providerName) }
      if c.config.usesToolForInlineReplies && (canUseLocal || c.config.temporaryLocalReplies) {
        Divider()
        SettingSwitch("Temporary local replies",
                      !canUseLocal ? "Paused until the local model is available." :
                        "Show a local reply while \(providerName) responds. Tab cancels queued requests. Sent requests may count toward your plan.",
                      value: $c.config.temporaryLocalReplies)
      }
      SettingsHint("Command-line tools can send chat text to cloud providers or run plugins.")
        .padding(.bottom, 12)
    }
  }

  private var device: some View {
    SettingsCard("On-device model") {
      SettingRow("LiquidAI \(LocalModel.name)", session.local == .unsupported
                 ? "Reinstall Autospeak to restore the local model helper." : nil) {
        if session.downloadTask != nil {
          ModelProgress(session: session)
        } else {
          switch session.local {
          case .unsupported: EmptyView()
          case .ready:
            Label(session.modelVerified ? "Verified" : "Installed", systemImage: "checkmark.circle")
              .foregroundStyle(Color.autospeakSecondary)
            Button("Verify") { session.checkModel() }
          case .missing:
            Button(session.needsRepair ? "Repair · 731 MB" : "Download 731 MB") { session.downloadModel() }
          }
        }
      }
      if let issue = session.downloadIssue, session.local == .missing {
        SettingsHint(issue).padding(.bottom, 12)
      }
      if canUseLocal && (c.config.usesLocalModel || c.config.refreshesOnDevice || c.config.temporaryLocalReplies) {
        Divider()
        SettingRow("Local context") {
          Picker("Local context", selection: $c.config.fullLocalHistory) {
            Text("Recent messages").tag(false)
            Text("Selected history").tag(true)
          }.labelsHidden().frame(width: 208, alignment: .trailing)
        }
        SettingsHint(c.config.fullLocalHistory
                     ? "Long conversations can take over a minute. Newest messages take priority."
                     : "Includes up to six earlier messages.")
          .padding(.bottom, 12)
      }
    }
  }

  var body: some View {
    routing
    if !canUseLocal { device }
    providerSettings.task { await session.loadCatalog(ifUnchangedFrom: c.config) }
    if canUseLocal { device }
  }
}
