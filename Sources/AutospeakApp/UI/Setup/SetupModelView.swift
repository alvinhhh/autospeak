import AutospeakCore
import SwiftUI

struct SetupModelView: View {
  @ObservedObject var guide: SetupGuide
  @ObservedObject var session: SettingsSession

  private var provider: ReplyProvider { guide.cli.provider }
  private var present: Bool { guide.executable(for: provider) != nil }

  private func choice(_ title: String, _ subtitle: String?, local: Bool) -> some View {
    let selected = guide.local == local
    let disabled = local && session.local == .unsupported
    return Button {
      guide.chooseLocal(local)
    } label: {
      HStack(spacing: 12) {
        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
          .font(.system(size: 18)).foregroundStyle(selected ? Color.autospeak : .secondary)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.system(size: 14, weight: .medium))
          if let subtitle { SettingsHint(subtitle).multilineTextAlignment(.leading) }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 16).padding(.vertical, 14)
      .background(Color.autospeak.opacity(selected ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 14))
      .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(
        selected ? Color.autospeak.opacity(0.8) : .primary.opacity(0.14), lineWidth: selected ? 1.5 : 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain).disabled(disabled)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier(local ? "setup.local" : "setup.cli")
  }

  private var localDescription: String {
    switch session.local {
    case .missing: "\(LocalModel.name) · 731 MB download"
    case .ready: LocalModel.name
    case .unsupported: "Reinstall Autospeak to use the local model."
    }
  }

  private var providerDescription: String {
    let names = ReplyProvider.allCases.filter { guide.executable(for: $0) != nil }.map(\.title)
    if names.isEmpty {
      return ReplyProvider.allCases.contains(where: guide.checking) ? "Checking for installed tools…" : "No tools found"
    }
    if names.count > 3 { return "\(names.count) tools found" }
    return names.formatted(.list(type: .and))
  }

  private func chooseExecutable() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.showsHiddenFiles = true
    panel.prompt = "Choose"
    panel.message = "Choose a trusted \(provider.command) executable."
    if panel.runModal() == .OK, let url = panel.url { guide.setExecutable(url.path) }
  }

  private var cliFields: some View {
    VStack(spacing: 11) {
      HStack {
        Picker("Provider", selection: Binding(get: { provider }, set: { guide.selectProvider($0) })) {
          ForEach(ReplyProvider.allCases, id: \.self) { item in
            Text(item.title + (guide.executable(for: item) == nil ? "" : " · Found")).tag(item)
          }
        }
        .accessibilityIdentifier("setup.provider")
        if !present {
          Button("Choose File…", action: chooseExecutable)
        }
      }
      if guide.checking(provider) {
        HStack {
          ProgressView().controlSize(.small).accessibilityLabel("Checking for \(provider.title)")
          if guide.cli.customPath != nil { Button("Reset") { guide.setExecutable("") } }
        }
      } else if !present {
        HStack {
          SettingsHint(guide.unavailableHint(for: provider))
          Spacer()
          if guide.cli.customPath != nil { Button("Reset") { guide.setExecutable("") } }
          Button("Check Again") { Task { await guide.detectProviders() } }
        }
      } else {
        LabeledContent(provider.requiresModel ? "Model ID" : "Model ID (optional)") {
          HStack(spacing: 6) {
            TextField("Model ID", text: Binding(get: { guide.cli.model }, set: { guide.selectModel($0) }),
                      prompt: Text(provider.modelHint))
              .textFieldStyle(.roundedBorder).labelsHidden()
              .accessibilityIdentifier("setup.modelID")
            if provider == .codex, !session.models.isEmpty {
              Menu {
                Button("Codex default") { guide.selectModel("") }
                Divider()
                ForEach(session.models) { model in
                  Button(model.name) { guide.selectModel(model.id) }
                }
              } label: {
                Image(systemName: "chevron.down")
              }
              .menuIndicator(.hidden).fixedSize()
              .accessibilityLabel("Choose a Codex model")
              .help("Choose a Codex model")
            }
          }
        }
        .task(id: provider) {
          if provider == .codex { await session.loadCatalog(ifUnchangedFrom: guide.original) }
        }
        if !guide.cli.valid {
          SettingsHint(guide.cli.model.isEmpty ? "Enter a model ID." : "Use a model ID without spaces or command flags.")
        }
      }
    }
    .padding(.horizontal, 4)
  }

  var body: some View {
    VStack(spacing: 12) {
      choice("On this Mac", localDescription, local: true)
      if session.downloadTask != nil {
        ModelProgress(session: session)
      } else if guide.local && session.local == .missing, let issue = session.downloadIssue {
        SettingsHint(issue)
      }
      choice("Command-line tool", guide.local ? providerDescription :
        "\(provider.title) receives chat text. Requests may count toward your plan.", local: false)
      if !guide.local {
        cliFields
      } else {
        SettingsHint(guide.localRoutingNote)
      }
    }
    .task(id: guide.lookupTargets) { await guide.detectProviders() }
  }
}
