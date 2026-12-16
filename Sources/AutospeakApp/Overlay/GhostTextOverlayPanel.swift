import AppKit
import AutospeakCore

enum GhostRenderResult: Equatable {
  case hidden
  case rendered(wasTruncated: Bool)
}

// Keep the glass transition inside the clearance between the caret and the first glyph.
func overlayProfile(for app: SupportedChatApp) -> ComposerVisualProfile {
  let p = ComposerVisualProfile.defaultProfile(for: app)
  guard app == .messages else { return p }
  return ComposerVisualProfile(
    app: app, strategy: p.strategy, leadingTextInset: p.leadingTextInset,
    trailingIconInset: p.trailingIconInset, verticalInset: p.verticalInset,
    placeholderMaskWidth: p.placeholderMaskWidth, caretClearance: p.caretClearance,
    featherWidth: min(p.featherWidth, 1), fontSize: p.fontSize, ghostTextAlpha: p.ghostTextAlpha)
}

@MainActor final class GhostTextOverlayPanel {
  private let panel = NSPanel(
    contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
    defer: false)
  private let view = NSImageView()
  var isPresented: Bool { panel.isVisible && view.image != nil }
  // The coordinator can reuse an empty field's patch as the user types. A
  // weak reference binds the metrics to exactly that patch without retaining it.
  private weak var placeholderPatch: CGImage?
  private var placeholderPlan: GhostOverlayRenderPlan?
  private var shown: (plan: GhostOverlayRenderPlan, text: String, result: GhostRenderResult, glass: CGImage?)?

  init() {
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.animationBehavior = .none
    panel.ignoresMouseEvents = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.contentView = view
    view.imageScaling = .scaleAxesIndependently
  }

  @discardableResult
  func show(_ c: AutospeakCoordinator, displays: [DisplayDescriptor], tabHintEnabled: Bool = true) -> GhostRenderResult {
    let engine = PlaceholderMaskEngine()
    let patch = c.latestComposerPatch
    let reference = patch != nil && patch === placeholderPatch ? placeholderPlan : nil
    guard let s = c.activeSnapshot, let app = c.activeApp, let text = c.activeGhostText,
      let plan = try? engine.buildRenderPlan(
        snapshot: s, app: app, profile: overlayProfile(for: app), displays: displays,
        composerPatchImage: patch, tabHintEnabled: tabHintEnabled, reusingPlaceholder: reference)
    else { return failedRender() }
    if s.isEmpty {
      placeholderPatch = patch
      placeholderPlan = patch == nil ? nil : plan
    }
    // A fresh capture may differ only in the blinking caret. For a solid
    // mask or a draft the plan completely specifies the output pixels.
    let usesGlass = plan.strategy == .verticalGradientClone && !plan.maskRectLocal.isEmpty
    let same = panel.isVisible && shown?.plan == plan && shown?.text == text
    if same, let shown, !usesGlass || reference != nil {
      return shown.result
    }
    guard let rendered = try? engine.renderOverlayImageDetailed(
      plan: plan, ghostText: text, composerPatchImage: patch), rendered.didDrawText
    else { return failedRender() }
    // Glass uses actual background rows. Only skip a replacement if those
    // rows also produced the same bitmap, including any alpha differences.
    if same, let shown, let previous = shown.glass?.dataProvider?.data,
       let current = rendered.image.dataProvider?.data, CFEqual(previous, current) {
      return shown.result
    }
    let image = NSImage(cgImage: rendered.image, size: plan.overlayFrameAppKit.size)
    if panel.frame != plan.overlayFrameAppKit { panel.setFrame(plan.overlayFrameAppKit, display: false) }
    view.image = image
    panel.displayIfNeeded()
    if !panel.isVisible { panel.orderFrontRegardless() }
    RuntimeDiagnostics.record("Overlay", "Inline text displayed")
    let result = GhostRenderResult.rendered(wasTruncated: rendered.wasTruncated)
    shown = (plan, text, result, usesGlass ? rendered.image : nil)
    return result
  }

  private func failedRender() -> GhostRenderResult {
    RuntimeDiagnostics.record("Overlay", "Inline text could not be drawn. Check composer size and display geometry.", issue: true)
    hide()
    return .hidden
  }

  func hide() {
    shown = nil
    if panel.isVisible { panel.orderOut(nil) }
    if view.image != nil { view.image = nil }
  }
}
