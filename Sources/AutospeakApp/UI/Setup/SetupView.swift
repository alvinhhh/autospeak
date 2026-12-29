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
        .background(SetupExampleFocus())
      HStack(spacing: 18) {
        HStack(spacing: 6) { KeyLabel(key: "Tab"); Text("Insert") }
        HStack(spacing: 6) { KeyLabel(key: "⌥ Tab").accessibilityLabel("Option Tab"); Text("Next reply") }
      }
      .font(.callout).foregroundStyle(Color.autospeakSecondary)
      .opacity(guide.example.accepted ? 0 : 1)
      .accessibilityHidden(guide.example.accepted)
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
      return "Inline replies run on this Mac. \(guide.localRoutingNote)"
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
      return guide.permissionAction?.title ?? "Continue"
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
    case .screen: PermissionStep(guide: guide, permission: .screen, compact: compact)
    case .accessibility: PermissionStep(guide: guide, permission: .accessibility, compact: compact)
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
      footer.disabled(guide.recovering)
    }
    .setupSurface()
  }
}

private struct SetupExampleFocus: NSViewRepresentable {
  func makeNSView(context: Context) -> SetupExampleFocusView { SetupExampleFocusView() }
  func updateNSView(_ view: SetupExampleFocusView, context: Context) {}
}

/// Give the preview its own responder, separate from SwiftUI's focused controls.
@MainActor final class SetupExampleFocusView: NSView {
  override var acceptsFirstResponder: Bool { true }
  override var canBecomeKeyView: Bool {
    super.canBecomeKeyView && (window as? SetupWindow)?.canFocusExample == true
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    setAccessibilityElement(false)
    (window as? SetupWindow)?.registerExampleFocus(self)
  }

  override func keyDown(with event: NSEvent) {
    let flags = event.modifierFlags.intersection([.option, .command, .control, .shift, .function])
    if event.keyCode == 48, flags.isEmpty || flags == .shift {
      if flags == .shift { window?.selectPreviousKeyView(self) }
      else { window?.selectNextKeyView(self) }
    } else {
      super.keyDown(with: event)
    }
  }
}

/// Keep a consumed Tab through key-up, even when acceptance or focus changes.
@MainActor final class SetupWindow: NSWindow {
  static let size = CGSize(width: 568, height: 582)
  static let minimum = CGSize(width: 462, height: 460)
  private weak var guide: SetupGuide?
  private weak var exampleFocus: SetupExampleFocusView?
  private var assignedInitialExampleFocus = false
  private var ownsTab = false

  fileprivate var canFocusExample: Bool {
    guide?.stage == .welcome && guide?.example.accepted == false && attachedSheet == nil
      && !NSWorkspace.shared.isVoiceOverEnabled && !NSApplication.shared.isFullKeyboardAccessEnabled
  }

  fileprivate func registerExampleFocus(_ view: SetupExampleFocusView) {
    exampleFocus = view
    guard !assignedInitialExampleFocus else { return }
    assignedInitialExampleFocus = true
    let initialHostingFocus = !isVisible && (firstResponder as? NSView).map { view.isDescendant(of: $0) } == true
    guard canFocusExample,
          firstResponder == nil || firstResponder === self || firstResponder === contentView
            || initialHostingFocus else { return }
    initialFirstResponder = view
    makeFirstResponder(view)
  }

  static func make(_ guide: SetupGuide) -> SetupWindow {
    let window = SetupWindow(contentRect: CGRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
    window.guide = guide
    window.title = "Set Up Autospeak"
    window.styleForSetup(SetupView(guide: guide))
    window.contentView?.layoutSubtreeIfNeeded()
    return window
  }

  override func sendEvent(_ event: NSEvent) {
    guard event.type == .keyDown || event.type == .keyUp else {
      super.sendEvent(event)
      return
    }
    if event.type == .keyDown, event.isARepeat, event.keyCode == 36 || event.keyCode == 76 { return }
    if event.keyCode == 48,
       handleExampleKey(event, voiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled,
                        fullKeyboardAccessEnabled: NSApplication.shared.isFullKeyboardAccessEnabled,
                        hasSheet: attachedSheet != nil) { return }
    super.sendEvent(event)
  }

  /// Return whether this event belongs to the preview rather than native navigation.
  func handleExampleKey(_ event: NSEvent, voiceOverEnabled: Bool,
                        fullKeyboardAccessEnabled: Bool, hasSheet: Bool) -> Bool {
    guard event.type == .keyDown || event.type == .keyUp else { return false }
    guard event.keyCode == 48 else { return false }
    if event.type == .keyUp {
      let consumed = ownsTab
      ownsTab = false
      return consumed
    }
    if event.isARepeat { return ownsTab }
    // A fresh press also recovers if its predecessor's key-up went to another window.
    ownsTab = false
    guard let guide, guide.stage == .welcome, !guide.example.accepted,
          let exampleFocus, firstResponder === exampleFocus,
          !voiceOverEnabled, !fullKeyboardAccessEnabled, !hasSheet else { return false }
    let flags = event.modifierFlags.intersection([.option, .command, .control, .shift, .function])
    guard flags.isEmpty || flags == .option else { return false }
    ownsTab = true
    if flags.isEmpty { guide.example.accept() } else { guide.example.next() }
    return true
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
