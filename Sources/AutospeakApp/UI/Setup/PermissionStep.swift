import SwiftUI

struct PermissionStep: View {
  @ObservedObject var guide: SetupGuide
  let permission: MacPermission
  let compact: Bool
  @State private var confirmReset = false
  @State private var dragging = false

  private var screen: Bool { permission == .screen }

  private func example(_ url: URL) -> some View {
    let icon: CGFloat = compact ? 44 : 56
    return VStack(spacing: compact ? 8 : 14) {
      HStack(spacing: 14) {
        ApplicationDrag(url: url) { dragging = $0 }
          .frame(width: icon, height: icon)
          .help("Drag Autospeak to System Settings")
          .accessibilityIdentifier("setup.drag")
        GeometryReader { geo in
          DragArrow(curve: DragCurve(from: CGPoint(x: 0, y: geo.size.height * 0.68),
                                     to: CGPoint(x: geo.size.width, y: geo.size.height * 0.53),
                                     lift: geo.size.height * 0.52),
                    dragging: dragging)
        }
        .frame(width: compact ? 68 : 90, height: icon)
        VStack(alignment: .leading, spacing: 7) {
          Capsule().fill(.secondary.opacity(0.18)).frame(width: 75, height: 4)
          HStack(spacing: 6) {
            AutospeakIcon().frame(width: 16, height: 16)
            Text("Autospeak").font(.system(size: 11, weight: .medium))
            Spacer()
          }
          .padding(5)
          .background(Color.autospeak.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
          Capsule().fill(.secondary.opacity(0.18)).frame(width: 53, height: 4)
        }
        .frame(width: 114)
        .padding(9)
        .background(.background, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(.quaternary))
        .accessibilityHidden(true)
        .allowsHitTesting(false)
      }
      Text("If Autospeak isn’t listed, drag the icon into System Settings.")
        .font(.callout).foregroundStyle(Color.autospeakSecondary)
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity)
  }

  @ViewBuilder private var help: some View {
    if guide.resetting {
      Text("Resetting access…")
    } else if guide.restarting {
      Text("Reopening Autospeak…")
    } else if guide.resetFailed {
      Text("Couldn’t reset access. Select Autospeak in System Settings, click −, then add it again with +.")
    } else if guide.restartFailed {
      Text("Quit Autospeak from the menu bar and reopen it from Applications.")
    } else if guide.openFailed {
      Text("Open System Settings → Privacy & Security → \(permission.name).")
    } else if guide.needsRestart && guide.canRestart {
      Text(guide.canReset
           ? "If the switch is on, quit and reopen Autospeak. If setup still stops here, reset access."
           : "If access is already on, quit and reopen Autospeak.")
    }
  }

  var body: some View {
    VStack(spacing: compact ? 10 : 19) {
      SetupHeading(title: permission.title,
                   note: screen ? "Autospeak reads the active chat window without recording audio."
                                : "Autospeak locates the message field and inserts replies when you press Tab.")
      VStack(alignment: .leading, spacing: compact ? 10 : 16) {
        HStack(spacing: 11) {
          Image(systemName: "gearshape.fill").font(.system(size: 23))
            .foregroundStyle(Color.autospeakSecondary).accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 4) {
            Text(permission.name).font(.headline)
            Text(screen ? "Turn on Autospeak in the top list." : "Turn on Autospeak.")
              .foregroundStyle(Color.autospeakSecondary)
          }
          .fixedSize(horizontal: false, vertical: true)
        }
        if let url = guide.appURL {
          Divider()
          example(url)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(compact ? 12 : 18)
      .background(Color.autospeak.opacity(0.065), in: RoundedRectangle(cornerRadius: 16))
      VStack(spacing: 8) {
        help.font(.callout).foregroundStyle(Color.autospeakSecondary)
          .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 12) {
          if let url = guide.appURL {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
          }
          if guide.opensSettings(for: permission) {
            Button("Check Again") { guide.recheck() }
              .accessibilityIdentifier("setup.recheck")
          }
          if guide.needsRestart, guide.canRestart {
            Button("Quit & Reopen") { guide.restart() }
          }
          if guide.canReset {
            Button("Reset Access…") { confirmReset = true }
              .accessibilityIdentifier("setup.reset")
          }
        }
        .buttonStyle(.link).disabled(guide.recovering)
      }
    }
    .alert("Reset \(permission.title.lowercased()) for Autospeak?", isPresented: $confirmReset) {
      Button("Cancel", role: .cancel) {}
      Button("Reset & Reopen", role: .destructive) { guide.resetAndRestart(permission) }
    } message: {
      Text("This removes only Autospeak’s entry in \(permission.name). After Autospeak reopens, allow access again.")
    }
  }
}
