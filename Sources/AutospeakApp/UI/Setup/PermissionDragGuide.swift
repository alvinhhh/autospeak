import AppKit
import SwiftUI

/// AppKit screen coordinates outside the panels, SwiftUI points inside the arrow.
struct PermissionPlacement: Equatable {
  static let tileSize = CGSize(width: 148, height: 128)
  let tile: CGRect
  let arrow: CGRect
  let curve: DragCurve

  private static func isPaneSize(_ frame: CGRect) -> Bool {
    frame.size.width >= 510 && frame.size.height >= 310 && frame.maxX.isFinite && frame.maxY.isFinite
  }

  init?(settings: CGRect, visible: CGRect) {
    guard Self.isPaneSize(settings), visible.height >= 300 else { return nil }
    // The first list is for screen and audio. The second is for audio only.
    // Leave the controls at the trailing edge entirely uncovered.
    let tip = CGPoint(x: settings.maxX - min(166, settings.width * 0.24), y: settings.maxY - 184)
    let safe = visible.insetBy(dx: 10, dy: 10)
    guard safe.contains(CGRect(x: tip.x - 28, y: tip.y - 28, width: 56, height: 56)) else { return nil }
    let size = Self.tileSize
    // If the window fills the display, put the source over the sidebar.
    // Round the origin inward on scaled displays without resizing the tile.
    let left = max(ceil(safe.minX), floor(settings.minX - size.width - 16))
    let bottom = min(floor(safe.maxY - size.height), max(ceil(safe.minY), floor(tip.y - 164)))
    let source = CGRect(origin: CGPoint(x: left, y: bottom), size: size)
    guard safe.contains(source), source.maxX < settings.minX + 205, tip.x > source.maxX + 78 else { return nil }
    tile = source
    let start = CGPoint(x: source.midX + 38, y: source.maxY - 49)
    let area = CGRect(x: start.x - 26, y: min(start.y, tip.y) - 32,
                      width: tip.x - start.x + 56, height: abs(tip.y - start.y) + 104).integral
    guard visible.contains(area) else { return nil }
    arrow = area
    curve = DragCurve(from: CGPoint(x: start.x - area.minX, y: area.maxY - start.y),
                      to: CGPoint(x: tip.x - area.minX, y: area.maxY - tip.y), lift: 62)
  }

  /// Window bounds are available before either permission is granted. Never
  /// capture the screen or inspect the contents of the user's permissions list.
  static func settingsFrame(in windows: [NSDictionary], pid: pid_t, primaryTop: CGFloat,
                            permission: MacPermission, localizedTitles: [String] = []) -> CGRect? {
    var pane: CGRect?
    for row in windows {
      guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
            let layer = row[kCGWindowLayer as String] as? Int,
            layer == 0 || layer == NSWindow.Level.modalPanel.rawValue else { continue }
      guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
            let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
      // macOS can report a separate status badge (66 × 20 pt) before the pane.
      if frame.width < 160 && frame.height < 64 { continue }
      // Even a full-size, untitled window may be a file chooser over the pane.
      // Wait for a single unambiguous Settings window before showing the guide.
      guard layer == 0, pane == nil, isPaneSize(frame) else { return nil }
      // Before Screen Recording is granted macOS can omit the window name.
      // When a title is available, check it even on a non-English Mac.
      if let name = row[kCGWindowName as String] as? String {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let titles = [permission.name] + localizedTitles
        if !title.isEmpty && !titles.contains(where: { title.caseInsensitiveCompare($0) == .orderedSame }) {
          return nil
        }
      }
      pane = CGRect(x: frame.minX, y: primaryTop - frame.maxY, width: frame.width, height: frame.height)
    }
    return pane
  }

  // Use the system's translation when present. These optional resources vary
  // by OS release, so always keep the built-in pane names as a fallback.
  static let paneTitles: [MacPermission: [String]] = {
    let settings = Bundle(path: "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex")
    func labels(_ keys: [String]) -> [String] {
      keys.compactMap { key in
        guard let label = settings?.localizedString(forKey: key, value: nil, table: nil),
              !label.isEmpty, label != key else { return nil }
        return label
      }
    }
    return [
      .screen: ["Screen Recording", "Screen & System Audio Recording"] +
        labels(["SCREEN_CAPTURE_HEADER", "SCREENANDAUDIOCAPTURE", "SCREEN_CAPTURE"]),
      .accessibility: ["Accessibility", "Device Control and Data Access"] + labels(["ACCESSIBILITY"])
    ]
  }()
}

struct DragTile: View {
  let app: URL
  let dragging: (Bool) -> Void
  let close: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      ApplicationDrag(url: app, dragging: dragging)
        .frame(width: 56, height: 56)
        .accessibilityIdentifier("setup.settings.drag")
        .help("Drag Autospeak into the app list")
      Text("Turn on Autospeak").font(.headline).padding(.top, 8)
      Text("Drag it in if it’s missing.").font(.system(size: 11))
        .foregroundStyle(Color.autospeakSecondary).padding(.top, 2)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 19))
    .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(.primary.opacity(0.14)))
    .overlay(alignment: .topTrailing) {
      Button(action: close) {
        Image(systemName: "xmark.circle.fill").font(.system(size: 15))
          .foregroundStyle(.secondary).frame(width: 28, height: 28).contentShape(Rectangle())
      }
      .buttonStyle(.plain).accessibilityLabel("Hide drag guide").padding(4)
    }
  }
}

/// The source accepts a drag without taking focus. The entire arrow, including
/// its animated icon, is a separate click-through window over System Settings.
@MainActor final class PermissionDragGuide {
  let tile = panel(interactive: true)
  let arrow = panel(interactive: false)
  private let locate: @MainActor (MacPermission) -> PermissionPlacement?
  private var timer: Timer?
  private var position: PermissionPlacement?
  private var presentation: UUID?
  private var tracking = false

  init(locate: @escaping @MainActor (MacPermission) -> PermissionPlacement? = PermissionDragGuide.locateSettings) {
    self.locate = locate
  }

  static func panel(interactive: Bool) -> NSPanel {
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.level = .floating
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = interactive
    panel.ignoresMouseEvents = !interactive
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.isMovable = false
    panel.animationBehavior = .none
    panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
    return panel
  }

  func show(_ permission: MacPermission, app: URL,
            schedule: (Timer) -> Void = { RunLoop.main.add($0, forMode: .common) },
            whileWaiting: @escaping @MainActor () -> Bool) {
    dismiss()
    let limit = ContinuousClock.now + .seconds(30)
    let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
      guard let self else { timer.invalidate(); return }
      MainActor.assumeIsolated {
        guard whileWaiting(), self.tracking || ContinuousClock.now < limit else { self.dismiss(); return }
        self.refresh(permission, app: app)
      }
    }
    self.timer = timer
    schedule(timer)
  }

  static func locateSettings(_ permission: MacPermission) -> PermissionPlacement? {
    guard let active = NSWorkspace.shared.frontmostApplication,
          active.bundleIdentifier == "com.apple.systempreferences" else { return nil }
    let screens = NSScreen.screens
    guard let top = screens.first?.frame.maxY,
          let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [NSDictionary],
          let frame = PermissionPlacement.settingsFrame(in: windows, pid: active.processIdentifier,
            primaryTop: top, permission: permission, localizedTitles: PermissionPlacement.paneTitles[permission] ?? [])
    else { return nil }
    return screens.lazy.compactMap { PermissionPlacement(settings: frame, visible: $0.visibleFrame) }.first
  }

  private func refresh(_ permission: MacPermission, app: URL) {
    guard !tracking else { return }
    guard let layout = locate(permission) else {
      // A sheet or a move between displays can temporarily obscure the target.
      if position != nil { hidePanels() }
      return
    }
    // AppKit can hide or move either panel without changing the target layout.
    if tile.frame != layout.tile { tile.setFrame(layout.tile, display: false) }
    if arrow.frame != layout.arrow { arrow.setFrame(layout.arrow, display: false) }
    if position == nil {
      let presentation = UUID()
      self.presentation = presentation
      tile.host(DragTile(app: app, dragging: { [weak self] in self?.dragging($0, presentation: presentation) },
                         close: { [weak self] in
                           guard let self, self.presentation == presentation else { return }
                           self.dismiss()
                         }), minimum: .zero)
    }
    if position?.curve != layout.curve {
      arrow.host(DragArrow(curve: layout.curve, large: true), minimum: .zero)
    }
    if !tile.isVisible { tile.orderFrontRegardless() }
    if !arrow.isVisible { arrow.orderFrontRegardless() }
    position = layout
  }

  private func dragging(_ active: Bool, presentation: UUID) {
    // A native drag can end after its source was dismissed and replaced.
    guard self.presentation == presentation, let position, tracking != active else { return }
    tracking = active
    // The actual drag image replaces only the animated icon, not the route.
    arrow.host(DragArrow(curve: position.curve, large: true, dragging: active), minimum: .zero)
  }

  func dismiss() {
    timer?.invalidate()
    timer = nil
    hidePanels()
  }

  private func hidePanels() {
    presentation = nil
    position = nil
    tracking = false
    for p in [tile, arrow] {
      p.orderOut(nil)
      p.contentView = nil
    }
  }
}
