import AutospeakCore
import SwiftUI

struct SetupModelView: View {
  @ObservedObject var guide: SetupGuide
  @ObservedObject var session: SettingsSession

  private var provider: ReplyProvider { guide.cli.provider }
  private var present: Bool { guide.found?[provider] != nil }

  private func choice(_ title: String, _ subtitle: String, local: Bool) -> some View {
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
          SettingsHint(subtitle).multilineTextAlignment(.leading)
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
    case .missing: "LiquidAI \(LocalModel.name) · 731 MB download"
    case .ready: "LiquidAI \(LocalModel.name) · Installed"
    case .unsupported: "Requires the on-device helper in Autospeak.app."
    }
  }

  private var providerDescription: String {
    if let found = guide.found {
      let names = ReplyProvider.allCases.filter { found[$0] != nil }.map(\.title)
      if names.isEmpty { return "Choose an installed command-line tool." }
      let remaining = names.count > 3 ? " and \(names.count - 3) more" : ""
      return "Found " + names.prefix(3).joined(separator: ", ") + remaining
    }
    return "Use Codex, Claude Code or another installed tool."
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
            Text(item.title + ((guide.found?[item] == nil) ? "" : " · Found")).tag(item)
          }
        }
        .accessibilityIdentifier("setup.provider")
        if guide.found != nil && !present {
          Button("Choose File…", action: chooseExecutable)
        }
      }
      if guide.found == nil {
        ProgressView().controlSize(.small).accessibilityLabel("Checking for installed tools")
      } else if !present {
        HStack {
          SettingsHint("Install \(provider.title) or choose a trusted \(provider.command) executable.")
          Spacer()
          if guide.cli.customPath != nil { Button("Reset") { guide.setExecutable("") } }
          Button("Check Again") { Task { await guide.detectProviders() } }
        }
      } else {
        if provider.requiresModel || !guide.cli.model.isEmpty {
          LabeledContent("Model") {
            TextField("Model ID", text: Binding(get: { guide.cli.model }, set: { value in
              guide.cli.changeModel(value.trimmingCharacters(in: .whitespacesAndNewlines), config: guide.original)
            }), prompt: Text(provider.modelHint))
            .textFieldStyle(.roundedBorder).labelsHidden()
          }
        }
        SettingsHint(!guide.cli.valid ? "Enter a valid model ID."
          : "Sign in to \(provider.title) before use. Chat text goes to this tool and may use your account allowance.")
          .multilineTextAlignment(.center)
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
      choice("Command-line tool", providerDescription, local: false)
      if guide.local {
        SettingsHint(guide.found != nil && guide.found?[guide.original.provider] == nil
                     ? "Inline replies stay on this Mac. For More Details, set up a command-line tool in Settings."
                     : "Inline replies stay on this Mac. More Details uses \(guide.original.provider.title).")
          .multilineTextAlignment(.center)
      } else {
        cliFields
      }
    }
    .task(id: [provider.rawValue, guide.cli.path]) { await guide.detectProviders() }
  }
}
