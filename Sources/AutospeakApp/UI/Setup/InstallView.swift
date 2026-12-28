import AppKit
import SwiftUI

struct InstallView: View {
  @ObservedObject var guide: InstallGuide

  static func window(_ guide: InstallGuide) -> NSWindow {
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: SetupWindow.size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.title = "Install Autospeak"
    window.styleForSetup(InstallView(guide: guide))
    return window
  }

  private var title: String {
    switch guide.status {
    case .install, .moveBack: "Move Autospeak to Applications"
    case .nameTaken: "Check the existing app"
    case .update: "Update Autospeak"
    case .moveOutAndBack: "Move Autospeak in Finder"
    case .movedElsewhere: "Autospeak has moved"
    case .installed: guide.otherCopyOpen ? "Autospeak is already open" : "Autospeak is installed"
    }
  }

  private var note: String {
    switch guide.status {
    case .install:
      if case .diskImage = guide.copy { return "Install the app before granting permissions. This copy is on a disk image." }
      return "macOS opened a temporary copy. Move the app in Finder before granting permissions."
    case .update(let installed):
      let sameVersion = installed.short == guide.version.short
      let from = sameVersion ? installed.label : installed.short
      let to = sameVersion ? guide.version.label : guide.version.short
      return "Update from \(from) to \(to) and keep your settings."
    case .nameTaken: return "There’s already an item named Autospeak.app here. Check it in Finder or install Autospeak in another folder."
    case .moveOutAndBack:
      return "macOS is running a temporary copy. In Finder, move Autospeak to the Desktop, then back to Applications."
    case .moveBack: return "Drag Autospeak back to Applications, then open it there."
    case .movedElsewhere: return "Open Autospeak from its new folder to continue. This copy will quit."
    case .installed:
      return guide.otherCopyOpen ? "Click the speech bubble in the menu bar to continue setup or change settings."
        : "Open it from Applications to continue setup. This copy will quit."
    }
  }

  private var hint: String? {
    if guide.openFailed { return "In Finder, choose Go → Applications." }
    let quit = "Quit the open copy from its speech bubble in the menu bar. Then drag this one to Applications"
    switch guide.status {
    case .install:
      if guide.otherCopyOpen { return quit + " or your usual folder." }
      return guide.copy.source == nil ? "Look for Autospeak in Downloads or on its disk image."
        : "In Finder, drag Autospeak to Applications and open it there."
    case .update:
      return guide.otherCopyOpen ? quit + " and choose Replace."
        : "Drag Autospeak to Applications and choose Replace. Then open it there."
    default: return nil
    }
  }

  private var actionName: String {
    switch guide.status {
    case .installed: guide.otherCopyOpen ? "Done" : "Show in Applications"
    case .install where guide.copy.source == nil: "Open Applications"
    case .moveBack, .movedElsewhere: "Open Applications"
    default: "Show in Finder"
    }
  }

  private func row(_ name: String, _ detail: String, @ViewBuilder icon: () -> some View) -> some View {
    HStack(spacing: 13) {
      icon().frame(width: 48, height: 48).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(name).font(.headline)
        SettingsHint(detail).lineLimit(1).truncationMode(.middle)
      }
      Spacer(minLength: 0)
    }
    .accessibilityElement(children: .combine)
  }

  private func path(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

  private var folderDetail: String {
    switch guide.status {
    case .installed: "Autospeak is here"
    case .update(let installed): "Autospeak \(installed.label)"
    case .nameTaken: path(guide.destination)
    default: path(guide.folder)
    }
  }

  private var locations: some View {
    VStack(alignment: .leading, spacing: 11) {
      if guide.status != .installed && guide.status != .moveBack {
        let source = guide.status == .moveOutAndBack ? guide.destination : guide.copy.source
        row("Autospeak", source.map { path($0.deletingLastPathComponent()) } ?? "Downloaded app") { AutospeakIcon() }
      }
      if ![.installed, .moveBack, .moveOutAndBack].contains(guide.status) {
        Image(systemName: "arrow.down").font(.system(size: 16, weight: .medium))
          .foregroundStyle(Color.autospeak).frame(width: 48).accessibilityHidden(true)
      }
      if guide.status != .moveOutAndBack {
        row("Applications", folderDetail) {
          Image(systemName: "folder.fill.badge.gearshape").resizable().scaledToFit()
            .symbolRenderingMode(.hierarchical).foregroundStyle(.blue)
        }
      }
    }
    .padding(17).frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.autospeak.opacity(0.065), in: RoundedRectangle(cornerRadius: 16))
  }

  private func content(compact: Bool) -> some View {
    VStack(spacing: compact ? 12 : 22) {
      if !compact {
        SetupSymbol(name: guide.status == .installed ? "checkmark.circle" : "arrow.down.app")
      }
      SetupHeading(title: title, note: note)
      if guide.status != .movedElsewhere { locations }
      if let hint { SettingsHint(hint).multilineTextAlignment(.center) }
    }
  }

  var body: some View {
    let done = guide.status == .installed && guide.otherCopyOpen
    VStack(spacing: 0) {
      GeometryReader { space in
        let compact = space.size.height < 432
        ScrollView {
          content(compact: compact).padding(.top, 34).padding(.bottom, compact ? 9 : 18)
            .frame(maxWidth: 434).padding(.horizontal, 30)
            .frame(maxWidth: .infinity, minHeight: space.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
      }
      Divider()
      HStack(spacing: 12) {
        if !done {
          Button("Quit") { guide.quit() }
            .buttonStyle(.plain).foregroundStyle(Color.autospeakSecondary)
            .accessibilityIdentifier("install.quit")
        }
        Spacer()
        Button {
          if done { guide.quit() } else { guide.showInFinder() }
        } label: {
          Text(actionName).fontWeight(.medium).frame(minWidth: 92)
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .accessibilityIdentifier("install.continue")
      }
      .controlSize(.large)
      .padding(.horizontal, 26).padding(.vertical, 18)
    }
    .setupSurface()
  }
}
