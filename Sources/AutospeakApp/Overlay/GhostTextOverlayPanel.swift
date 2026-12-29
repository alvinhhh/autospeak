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
  private var shown: (input: PlaceholderMaskEngine.OverlayInput, text: String, maxCharacters: Int, result: GhostRenderResult, glass: CGImage?)?
  private(set) var renderAttempts = 0
  private(set) var imageReplacements = 0
  private(set) var frameRepairs = 0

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
    let canvas = NSView()
    canvas.addSubview(view)
    panel.contentView = canvas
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
    let maxCharacters = c.config.maxGhostTextCharacters
    let same = isPresented && shown?.input.plan == plan && shown?.text == text &&
      shown?.maxCharacters == maxCharacters
    if same, let shown, !usesGlass || reference != nil {
      repairFrame(plan.overlayFrameAppKit, display: true)
      return shown.result
    }
    guard let input = try? engine.prepareOverlay(plan: plan, composerPatchImage: patch) else { return failedRender() }
    if same, let shown, shown.input == input {
      repairFrame(plan.overlayFrameAppKit, display: true)
      return shown.result
    }
    renderAttempts += 1
    guard let rendered = try? engine.renderOverlayImageDetailed(input, ghostText: text, maxCharacters: maxCharacters), rendered.didDrawText
    else { return failedRender() }
    // Changed rows can still produce identical pixels beneath the text.
    // Keep the full byte comparison as a fallback before replacing the image.
    if same, let shown, let previous = shown.glass?.dataProvider?.data,
       let current = rendered.image.dataProvider?.data, CFEqual(previous, current) {
      self.shown = (input, text, maxCharacters, shown.result, shown.glass)
      repairFrame(plan.overlayFrameAppKit, display: true)
      return shown.result
    }
    let image = NSImage(cgImage: rendered.image, size: plan.overlayFrameAppKit.size)
    repairFrame(plan.overlayFrameAppKit)
    imageReplacements += 1
    view.image = image
    panel.displayIfNeeded()
    if !panel.isVisible { panel.orderFrontRegardless() }
    RuntimeDiagnostics.record("Overlay", "Inline text displayed")
    let result = GhostRenderResult.rendered(wasTruncated: rendered.wasTruncated)
    shown = (input, text, maxCharacters, result, usesGlass ? rendered.image : nil)
    return result
  }

  private func repairFrame(_ frame: CGRect, display: Bool = false) {
    // AppKit rounds window bounds. Keep the fractional position and size of
    // a zoomed editor inside that window so a stable frame needs no repair.
    let bounds = frame.integral
    let target = frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
    guard panel.frame != bounds || view.frame != target else { return }
    if panel.frame != bounds { panel.setFrame(bounds, display: false) }
    if view.frame != target { view.frame = target }
    if display { panel.displayIfNeeded() }
    frameRepairs += 1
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
