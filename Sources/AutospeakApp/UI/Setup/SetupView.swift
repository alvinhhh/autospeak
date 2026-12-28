import AppKit
import AutospeakCore
import SwiftUI

struct SetupHeading: View {
  let title: String
  let note: String?
  var body: some View {
    VStack(spacing: 9) {
      Text(title).font(.system(size: 27, weight: .semibold))
        .accessibilityAddTraits(.isHeader)
      if let note {
        Text(note).font(.system(size: 14)).foregroundStyle(Color.autospeakSecondary)
          .lineSpacing(2).frame(maxWidth: 405)
      }
    }
    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
  }
}

struct SetupSymbol: View {
  let name: String
  var body: some View {
    Image(systemName: name).font(.system(size: 36, weight: .medium)).foregroundStyle(Color.autospeak)
      .frame(width: 74, height: 74)
      .background(Color.autospeak.opacity(0.085), in: RoundedRectangle(cornerRadius: 21))
      .accessibilityHidden(true)
  }
}

private struct SetupSurface: ViewModifier {
  @Environment(\.colorScheme) private var scheme
  func body(content: Content) -> some View {
    content.tint(Color.autospeakFill)
      .background {
        ZStack {
          Color(nsColor: scheme == .light ? .textBackgroundColor : .windowBackgroundColor)
          LinearGradient(colors: [.autospeak.opacity(0.075), .clear], startPoint: .top, endPoint: .center)
        }
      }
      .ignoresSafeArea()
  }
}

extension View {
  func setupSurface() -> some View { modifier(SetupSurface()) }
}

extension NSWindow {
  func styleForSetup<Content: View>(_ root: Content) {
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    isReleasedWhenClosed = false
    host(root, minimum: SetupWindow.minimum)
    setContentSize(SetupWindow.size)
    center()
  }
}

struct SetupView: View {
  @ObservedObject var guide: SetupGuide
  @ObservedObject private var session: SettingsSession
  init(guide: SetupGuide) {
    self.guide = guide
    session = guide.session
  }

  private var progress: some View {
    let repair = guide.purpose == .repair
    let count = repair ? 3 : SetupGuide.Stage.allCases.count
    let step = repair ? (guide.stage == .apps ? count : guide.stage.rawValue) : guide.stage.rawValue + 1
    return HStack(spacing: 5) {
      ForEach(1...count, id: \.self) { i in
        Capsule().fill(i <= step ? Color.autospeak : Color.primary.opacity(0.13))
          .frame(width: 21, height: 4)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Setup progress")
    .accessibilityValue("Step \(step) of \(count)")
    .padding(.top, 21).padding(.bottom, 6)
  }

  private func heading(_ title: String, _ note: String? = nil) -> some View { SetupHeading(title: title, note: note) }
  private func symbol(_ name: String) -> some View { SetupSymbol(name: name) }

  private func welcome(compact: Bool) -> some View {
    VStack(spacing: compact ? 12 : 20) {
      AutospeakIcon().frame(width: compact ? 48 : 78, height: compact ? 48 : 78)
        .accessibilityHidden(true)
      heading("Set up Autospeak")
      ReplyExample(sample: $guide.example)
        .font(.system(size: 14))
      HStack(spacing: 18) {
        HStack(spacing: 6) { KeyLabel(key: "Tab"); Text("Insert") }
        HStack(spacing: 6) { KeyLabel(key: "⌥ Tab").accessibilityLabel("Option Tab"); Text("Next reply") }
      }
      .font(.callout).foregroundStyle(Color.autospeakSecondary)
      .opacity(guide.example.accepted ? 0 : 1)
      .accessibilityHidden(guide.example.accepted)
    }
  }

  @ViewBuilder private var dragIcon: some View {
    let icon = AutospeakIcon().frame(width: 48, height: 48)
    if let url = guide.appURL {
      icon.onDrag { NSItemProvider(object: url as NSURL) }
        .help("Drag Autospeak into System Settings")
        .accessibilityElement().accessibilityLabel("Autospeak app")
        .accessibilityHint("Drag this icon into System Settings or use Show in Finder.")
    } else { icon.accessibilityHidden(true) }
  }

  private func permission(_ permission: MacPermission, compact: Bool) -> some View {
    let screen = permission == .screen
    let requested = guide.opensSettings(for: permission)
    return VStack(spacing: compact ? 12 : 19) {
      if !compact { symbol(screen ? "macwindow" : "cursorarrow.click.2") }
      heading(screen ? "Screen access" : (permission.name == "Accessibility" ? "Accessibility" : "Device control"),
              screen ? "Autospeak reads the active chat window. It doesn’t record audio."
              : "Autospeak finds the message field and inserts replies when you press Tab.")
      VStack(alignment: .leading, spacing: 14) {
        HStack(alignment: .top, spacing: 11) {
          Image(systemName: "gearshape.fill").foregroundStyle(Color.autospeakSecondary)
            .font(.system(size: 21)).frame(width: 28).accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 4) {
            Text("Privacy & Security").foregroundStyle(Color.autospeakSecondary).font(.callout)
            Text(permission.name).font(.headline)
          }
        }
        Divider()
        HStack(spacing: 13) {
          dragIcon
          VStack(alignment: .leading, spacing: 4) {
            Text("Enable Autospeak").fontWeight(.medium)
            if let url = guide.appURL {
              SettingsHint("If Autospeak isn’t listed, drag this icon into the list.")
              Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .buttonStyle(.link).font(.callout)
            }
          }
          Spacer(minLength: 0)
          if guide.appURL != nil {
            Image(systemName: "arrow.up.right").foregroundStyle(Color.autospeakSecondary)
              .accessibilityHidden(true)
          }
        }
      }
      .padding(17).frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.autospeak.opacity(0.065), in: RoundedRectangle(cornerRadius: 16))
      if requested {
        VStack(spacing: 5) {
          if guide.openFailed {
            SettingsHint("Open System Settings → Privacy & Security → \(permission.name).")
          } else if guide.needsRestart {
            SettingsHint(guide.restartFailed ? "Quit Autospeak from the menu bar and open it again."
                         : "If access is already on, quit and reopen Autospeak.")
          }
          HStack(spacing: 14) {
            Button("Check Again") { guide.recheck() }
            if guide.needsRestart && guide.canRestart {
              Button("Quit & Reopen") { guide.restart() }.disabled(guide.restarting)
            }
          }
          .buttonStyle(.link)
        }
        .multilineTextAlignment(.center)
      }
    }
  }

  private func app(_ name: String, _ app: SupportedChatApp) -> some View {
    SettingSwitch(name, value: Binding(get: { guide.apps.contains(app) }, set: { enable in
      if enable { guide.apps.insert(app) } else { guide.apps.remove(app) }
    }))
  }

  private var summary: String? {
    let config = guide.proposal
    if guide.apps.isEmpty { return "Choose at least one app." }
    if config.usesLocalModel {
      if let tools = guide.found, tools[config.provider] == nil { return nil }
      let features = config.refreshesOnDevice ? "More Details sends" : "⌥R and More Details send"
      return "\(features) chat text to \(config.provider.title)."
    }
    let when = guide.automatic ? "automatically" : "on request"
    return "Autospeak sends chat text to \(config.provider.title) \(when). Requests may count toward your plan."
  }

  private func apps(compact: Bool) -> some View {
    VStack(spacing: compact ? 9 : 15) {
      if !compact || guide.purpose == .repair { symbol("text.bubble") }
      if guide.purpose == .repair {
        heading("Access restored", guide.original.isEnabled ? nil : "Autospeak is paused. Enable it from the menu bar.")
      } else {
        heading("Choose apps")
        SettingsCard {
          app("Discord", .discord)
          Divider()
          app("Messages", .messages)
          Divider()
          app("Instagram Direct in a browser", .instagram)
          if guide.original.enabledApps.contains(.genericBrowserChat) {
            Divider()
            app("Other allowed chat websites", .genericBrowserChat)
          }
          Divider()
          SettingSwitch("Suggest automatically", guide.automatic ? nil : "Press ⌥R for a suggestion.", value: $guide.automatic)
        }
        if let summary {
          Text(summary).foregroundStyle(Color.autospeakSecondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private var actionName: String {
    switch guide.stage {
    case .welcome: return "Continue"
    case .model:
      if guide.local, session.local == .missing, session.downloadTask == nil {
        return session.downloadIssue != nil ? "Retry Download" : "Download 731 MB"
      }
      if guide.local, let progress = session.downloadProgress {
        return progress == .verifying ? "Verifying…" : "Downloading…"
      }
      return "Continue"
    case .apps:
      switch guide.purpose {
      case .firstRun: return "Enable Autospeak"
      case .edit: return "Save Changes"
      case .repair: return "Done"
      }
    case .screen, .accessibility:
      if let permission = guide.stage.permission, guide.opensSettings(for: permission) { return "Open System Settings" }
      return guide.stage.permission?.actionName ?? "Continue"
    }
  }

  private var footer: some View {
    let download = guide.stage == .model && guide.local && session.local == .missing && session.downloadTask == nil
    return HStack(spacing: 12) {
      if guide.stage == .welcome || guide.purpose == .repair {
        if guide.purpose != .repair || guide.stage != .apps {
          Button(guide.purpose == .edit ? "Cancel" : "Set Up Later", action: guide.onClose)
            .buttonStyle(.plain).foregroundStyle(Color.autospeakSecondary)
        }
      } else {
        Button("Back") { guide.back() }
          .accessibilityIdentifier("setup.back")
      }
      Spacer()
      Button {
        if download { session.downloadModel() } else { guide.advance() }
      } label: {
        Text(actionName).fontWeight(.medium).frame(minWidth: 92)
      }
      .disabled(!download && !guide.canContinue)
      .buttonStyle(.borderedProminent)
      .keyboardShortcut(.defaultAction)
      .accessibilityIdentifier("setup.continue")
    }
    .controlSize(.large)
    .padding(.horizontal, 26).padding(.vertical, 18)
  }

  @ViewBuilder private func step(compact: Bool) -> some View {
    switch guide.stage {
    case .welcome: welcome(compact: compact)
    case .screen: permission(.screen, compact: compact)
    case .accessibility: permission(.accessibility, compact: compact)
    case .model:
      VStack(spacing: compact ? 12 : 18) {
        if !compact { symbol("cpu") }
        heading("Choose a reply model")
        SetupModelView(guide: guide, session: session)
      }
    case .apps: apps(compact: compact)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      progress
      GeometryReader { space in
        let compact = space.size.height < 432
        ScrollView {
          step(compact: compact).padding(.vertical, compact ? 9 : 18)
            .frame(maxWidth: 434).padding(.horizontal, 30)
            .frame(maxWidth: .infinity, minHeight: space.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
        .id(guide.stage)
      }
      Divider()
      footer
    }
    .setupSurface()
  }
}

/// Handle the example inside its own window. Tab returns to normal navigation
/// after acceptance, and VoiceOver users can use the example buttons directly.
@MainActor final class SetupWindow: NSWindow {
  static let size = CGSize(width: 568, height: 582)
  static let minimum = CGSize(width: 462, height: 460)
  private weak var guide: SetupGuide?

  static func make(_ guide: SetupGuide) -> SetupWindow {
    let window = SetupWindow(contentRect: CGRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
    window.guide = guide
    window.title = "Set Up Autospeak"
    window.styleForSetup(SetupView(guide: guide))
    return window
  }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, event.isARepeat, event.keyCode == 36 || event.keyCode == 76 { return }
    if event.type == .keyDown, event.keyCode == 48, let guide, guide.stage == .welcome,
       !guide.example.accepted, !NSWorkspace.shared.isVoiceOverEnabled, attachedSheet == nil {
      let flags = event.modifierFlags.intersection([.option, .command, .control, .shift, .function])
      if flags == .option || flags.isEmpty {
        if !event.isARepeat {
          if flags.isEmpty { guide.example.accept() } else { guide.example.next() }
        }
        return
      }
    }
    super.sendEvent(event)
  }
}

/// Point out the menu bar control once, after an explicit first activation.
struct FirstRunTip: View {
  let automatic: Bool
  let close: () -> Void
  let settings: () -> Void
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 9) {
        AutospeakIcon().frame(width: 32, height: 32).accessibilityHidden(true)
        Text("Chat shortcuts").font(.system(size: 15, weight: .semibold))
        Spacer()
        Button(action: close) {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).font(.system(size: 16))
        }
        .buttonStyle(.plain).accessibilityLabel("Close")
      }
      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
        if !automatic {
          GridRow { KeyLabel(key: "⌥ R").accessibilityLabel("Option R"); Text("Request a reply") }
        }
        GridRow { KeyLabel(key: "Tab"); Text("Insert") }
        GridRow { KeyLabel(key: "⌥ Tab").accessibilityLabel("Option Tab"); Text("Next reply") }
        GridRow { KeyLabel(key: "Esc"); Text("Dismiss") }
      }
      HStack {
        Button("Settings…", action: settings)
        Spacer()
        Button("Done", action: close).keyboardShortcut(.defaultAction)
      }
    }
    .frame(width: 244).padding(17)
  }
}
