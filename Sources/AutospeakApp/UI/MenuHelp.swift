import AppKit
import AutospeakCore

extension AutospeakCoordinator.InlineWaitReason {
  var label: String {
    switch self {
    case .manual: "Automatic suggestions off"
    case .emptyFieldRequired: "Waiting for an empty field"
    case .clickField: "Click the message field"
    case .draftUnavailable: "Can’t complete this draft"
    case .afterSend: "Waiting for a new message"
    case .dismissed: "Suggestion dismissed"
    }
  }
}

/// Opening the menu is offline. Each action opens a fixed project page,
/// without attaching chat content or diagnostics.
@MainActor final class MenuHelp: NSObject {
  private let open: (URL) -> Void
  let item = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")

  init(open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
    self.open = open
    super.init()
    item.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)
    let menu = NSMenu(title: item.title)
    func add(_ title: String, _ path: String) {
      let entry = menu.addItem(withTitle: title, action: #selector(visit(_:)), keyEquivalent: "")
      entry.target = self
      entry.representedObject = URL(string: "https://github.com/alvinhhh/autospeak/" + path)
    }
    add("Autospeak Guide", "blob/main/docs/guide.md")
    add("Troubleshooting", "blob/main/docs/guide.md#troubleshooting")
    add("Privacy", "blob/main/docs/privacy.md")
    menu.addItem(.separator())
    add("Releases on GitHub", "releases")
    add("Report an Issue…", "issues/new")
    item.submenu = menu
  }

  @objc private func visit(_ sender: NSMenuItem) {
    guard let url = sender.representedObject as? URL else { return }
    open(url)
  }
}
