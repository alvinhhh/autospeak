import AutospeakCore
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import Vision

final class ScreenCaptureService: WindowContextCapturing, Sendable {
  private let tracker: AccessibilityTracker
  @MainActor var onFirstComposerCapture: ((FocusedComposerSnapshot) -> Void)?

  init(tracker: AccessibilityTracker) { self.tracker = tracker }

  func hasScreenRecordingPermission() -> Bool { CGPreflightScreenCaptureAccess() }
  func requestScreenRecordingPermission() {
    _ = CGRequestScreenCaptureAccess()
    // On modern macOS, requesting SCShareableContent is what reliably triggers the Screen Recording TCC dialog & registers the app in System Settings.
    Task {
      _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }
  }

  func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws
    -> CapturedWindowContext
  {
    try await readContext(for: snapshot, includePNGData: includePNGData, needsPatch: true)
  }

  func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
    try await readContext(for: snapshot, includePNGData: false, needsPatch: false)
  }

  @MainActor private func verifiedAnchor(for snapshot: FocusedComposerSnapshot, needsPatch: Bool) -> ConversationAnchor? {
    guard let anchor = tracker.conversationAnchor(for: snapshot) else { return nil }
    // Release the capture worker immediately. AppKit can build the first panel
    // on its next turn while the worker waits for the editor and window server.
    if needsPatch, snapshot.canSuggestInline, let prepare = onFirstComposerCapture {
      DispatchQueue.main.async { prepare(snapshot) }
    }
    return anchor
  }

  private func readContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool, needsPatch: Bool) async throws -> CapturedWindowContext {
    try await Self.withScreenAccess(check: hasScreenRecordingPermission) {
      try await readWindow(snapshot, includePNGData: includePNGData, needsPatch: needsPatch)
    }
  }

  // A permission change can race a read, including the text-only fallback
  // after a failed screenshot. Neither result may authorize a reply.
  static func requireScreenAccess(_ check: () -> Bool = CGPreflightScreenCaptureAccess) throws {
    guard check() else { throw AutospeakError.privacyBlocked("Screen Recording permission required") }
  }

  static func withScreenAccess<Value>(check: () -> Bool, read: () async throws -> Value) async throws -> Value {
    try requireScreenAccess(check)
    let result: Value
    do { result = try await read() } catch {
      try requireScreenAccess(check)
      throw error
    }
    try requireScreenAccess(check)
    return result
  }

  private func readWindow(_ snapshot: FocusedComposerSnapshot, includePNGData: Bool, needsPatch: Bool) async throws -> CapturedWindowContext {
    guard let windowID = snapshot.windowID else {
      throw AutospeakError.captureUnavailable("Unambiguous focused window identity required")
    }
    guard let contentFrameAX = snapshot.contentFrameAX else {
      throw AutospeakError.captureUnavailable("Verified conversation container bounds required")
    }
    guard let anchor = await verifiedAnchor(for: snapshot, needsPatch: needsPatch && !includePNGData) else {
      throw AutospeakError.captureUnavailable("The active conversation changed.")
    }
    // Independent window capture and AX traversal are separate IPC paths. Overlap
    // them on the first read. Steady-state text checks never start a screen capture.
    let requiresSender = [.messages, .discord, .instagram].contains(anchor.app)
    let wantsImage = includePNGData && anchor.settings.window == 0 && requiresSender
    let tryCrop = needsPatch && !wantsImage && requiresSender
    async let appearance = tryCrop ? capture(snapshot, windowID: windowID, composerOnly: true) : nil
    let reader = ConversationReader(anchor: anchor, snapshot: snapshot, collectRegions: wantsImage)
    let reading = try reader.read()
    if let watch = reading.watch, !Task.isCancelled {
      await tracker.watchTranscript(watch, for: snapshot)
    }
    // Bare OCR has no sender boundaries. On a supported messenger, wait
    // for a verified transcript instead of guessing that its last line is incoming.
    let page = reading.page ?? (requiresSender ? ConversationPage(messages: []) : nil)
    let details = wantsImage && reading.pane != nil
      ? DetailsSource(page: reading.page, regions: reading.regions) : nil
    if let page, !needsPatch, details == nil {
      return CapturedWindowContext(transcript: "", page: page)
    }

    let shot: WindowImage
    do {
      if page != nil, let cropped = try await appearance {
        shot = cropped
      } else {
        shot = try await capture(snapshot, windowID: windowID, composerOnly: requiresSender && details == nil)
      }
    } catch where wantsImage {
      if case AutospeakError.privacyBlocked = error { throw error }
      try Task.checkCancellation()
      let fresh = try reader.read()
      return CapturedWindowContext(transcript: "", page: fresh.page ?? ConversationPage(messages: []))
    }
    try Task.checkCancellation()
    let image = shot.image
    let patch = Self.detachedPatch(from: image, crop: shot.crop, empty: snapshot.isEmpty)
    if let details {
      // Repeat the AX read with the same clock. Even a small shift tolerated
      // for the composer swatch can put other pixels inside a message body.
      let fresh = try reader.read()
      var png: Data?
      if reading.matchesImageSource(fresh),
         let pane = Self.conversationBounds(content: contentFrameAX, composer: snapshot.inputFrameAX, pane: fresh.pane) {
        png = details.png(from: image, window: shot.frame, expectedWindow: snapshot.windowFrameAX,
                          pane: pane, recognize: Self.recognizeText)
      }
      try Task.checkCancellation()
      return CapturedWindowContext(transcript: "", page: fresh.page ?? ConversationPage(messages: []),
                                   screenshotPNGData: png, screenshotIsIncomingOnly: png != nil,
                                   composerBackgroundPatch: patch, composerCropOriginInWindowPixels: shot.origin)
    }
    if let page {
      switch anchor.app {
      case .messages: RuntimeDiagnostics.record("Capture", "Read Messages transcript")
      case .discord: RuntimeDiagnostics.record("Capture", "Read Discord channel messages")
      case .instagram: RuntimeDiagnostics.record("Capture", "Read Instagram Direct messages")
      default: break
      }
      return CapturedWindowContext(transcript: "", page: page, composerBackgroundPatch: patch,
                                   composerCropOriginInWindowPixels: shot.origin)
    }
    guard let pane = Self.conversationBounds(content: contentFrameAX, composer: snapshot.inputFrameAX, pane: reading.pane),
          let crop = Self.paneCrop(pane, window: shot.frame, image: image),
          let paneImage = image.cropping(to: crop)
    else { throw AutospeakError.captureUnavailable("Conversation pane unavailable.") }
    let joined = try Self.recognizeText(paneImage).map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
    RuntimeDiagnostics.record("Capture", joined.isEmpty ? "No text recognized above the composer." : "Window capture and OCR succeeded", issue: joined.isEmpty)
    return CapturedWindowContext(transcript: joined, composerBackgroundPatch: patch,
                                 composerCropOriginInWindowPixels: shot.origin)
  }

  struct RecognizedLine {
    let text: String
    let box: CGRect // Vision's normalized, bottom-left coordinates
  }

  private static func recognizeText(_ image: CGImage) throws -> [RecognizedLine] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    try VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }.map {
      RecognizedLine(text: $0.topCandidates(1).first?.string ?? "", box: $0.boundingBox)
    }
  }

  private static func paneCrop(_ pane: CGRect, window: CGRect, image: CGImage) -> CGRect? {
    guard let rect = CoordinateConverter.windowRelativePixelRect(
      forAXRect: pane, insideWindowAX: window, imageWidthPixels: image.width, imageHeightPixels: image.height
    ), let crop = wholePixels(rect), crop.width >= 40, crop.height >= 40 else { return nil }
    return crop
  }

  private static func wholePixels(_ rect: CGRect) -> CGRect? {
    guard rect.size.width > 0, rect.size.height > 0, !rect.isInfinite,
          rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
    let x = ceil(rect.minX), y = ceil(rect.minY)
    let right = floor(rect.maxX), bottom = floor(rect.maxY)
    guard right > x, bottom > y else { return nil }
    return CGRect(x: x, y: y, width: right - x, height: bottom - y)
  }

  struct DetailsSource {
    // Text needs an exact OCR match. An attachment has its own verified
    // element and message ID, but no accessible transcript of its pixels.
    private let bodies: [(frame: CGRect, text: String?)]

    init?(page: ConversationPage?, regions: MessageRegions) {
      guard let page, !page.reachedReadLimit else { return nil }
      let incoming = page.messages.filter { $0.visible && $0.author.isIncoming }
      let allowed = regions.allowed
      // Readers record bodies in page order. A missing or excluded body
      // breaks that correspondence. A media label cannot verify its pixels.
      guard !allowed.isEmpty, allowed.count == incoming.count else { return nil }
      for (index, body) in allowed.enumerated() {
        guard !allowed.prefix(index).contains(where: { !$0.frame.intersection(body.frame).isEmpty }) else { return nil }
      }
      let privacy = PrivacyGuard()
      let raw = page.messages.map(\.textForPrivacyScan)
      let clean = raw.map(PromptSanitizer.sanitizeSingleLinePreserveEmoji)
      // Scan before filtering senders or visibility. The label of a secret
      // may be in a different row, including one outside the pane.
      guard !privacy.containsSensitivePatterns(in: raw.joined(separator: "\n")),
            !privacy.containsSensitivePatterns(in: clean.joined(separator: "\n")) else { return nil }
      bodies = zip(allowed, incoming).compactMap { body, message in
        if message.media != nil {
          guard let id = body.attachmentID, !id.isEmpty, message.id == id else { return nil }
          return (body.frame, nil)
        }
        guard body.attachmentID == nil else { return nil }
        let text = PromptSanitizer.sanitizeSingleLinePreserveEmoji(message.text)
        return text.isEmpty ? nil : (body.frame, text)
      }
      guard !bodies.isEmpty,
            !privacy.containsSensitivePatterns(in: bodies.compactMap(\.text).joined(separator: "\n")) else { return nil }
    }

    func png(from image: CGImage, window: CGRect, expectedWindow: CGRect, pane: CGRect,
             recognize: (CGImage) throws -> [RecognizedLine]) -> Data? {
      guard window == expectedWindow, let crop = ScreenCaptureService.paneCrop(pane, window: window, image: image),
            let paneImage = image.cropping(to: crop) else { return nil }
      var rects: [CGRect] = []
      for body in bodies {
        guard let pixels = CoordinateConverter.windowRelativePixelRect(
          forAXRect: body.frame, insideWindowAX: window,
          imageWidthPixels: image.width, imageHeightPixels: image.height
        ), let part = ScreenCaptureService.wholePixels(pixels.intersection(crop)) else { return nil }
        rects.append(part.offsetBy(dx: -crop.minX, dy: -crop.minY))
      }
      guard let isolated = ScreenCaptureService.incomingImage(paneImage, topLeftRects: rects),
            let lines = try? recognize(isolated), !lines.isEmpty,
            !PrivacyGuard().containsSensitivePatterns(in: lines.map(\.text).joined(separator: "\n")) else { return nil }

      // A single recognized line cannot authorize the rest of a bubble.
      // Require the complete AX text in each body, then copy only the pixels
      // that also lie inside the corresponding recognized lines.
      let width = CGFloat(isolated.width), height = CGFloat(isolated.height)
      var recognized = Array(repeating: [String](), count: bodies.count)
      var verified: [CGRect] = []
      for line in lines {
        let box = line.box
        guard !PromptSanitizer.sanitizeSingleLinePreserveEmoji(line.text).isEmpty,
              box.size.width > 0, box.size.height > 0,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(box) else { return nil }
        let pixels = CGRect(x: box.minX * width, y: (1 - box.maxY) * height,
                            width: box.width * width, height: box.height * height)
        guard let part = ScreenCaptureService.wholePixels(pixels),
              let index = rects.firstIndex(where: { $0.contains(part) }) else { return nil }
        recognized[index].append(line.text)
        if bodies[index].text != nil { verified.append(part) }
      }
      for (index, lines) in recognized.enumerated() {
        if let text = bodies[index].text {
          guard PromptSanitizer.sanitizeSingleLinePreserveEmoji(lines.joined(separator: " ")) == text else { return nil }
        } else if !lines.isEmpty {
          // Never infer that an attachment is safe from a different bubble's OCR.
          guard !PrivacyGuard().containsSensitivePatterns(in: lines.joined(separator: " ")) else { return nil }
          verified.append(rects[index])
        }
      }
      guard let result = ScreenCaptureService.incomingImage(isolated, topLeftRects: verified) else { return nil }
      return try? ScreenCaptureService.encodeScaledPNG(result, maxDimension: 1600)
    }
  }

  private struct WindowImage: Sendable {
    let image: CGImage
    let frame: CGRect
    let crop: CGRect
    let origin: CGPoint
  }

  private func capture(_ snapshot: FocusedComposerSnapshot, windowID: CGWindowID,
                       composerOnly: Bool) async throws -> WindowImage {
    try Task.checkCancellation()
    try Self.requireScreenAccess()
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    try Task.checkCancellation()
    guard let window = content.windows.first(where: {
      $0.windowID == windowID && $0.owningApplication?.processID == snapshot.processID && $0.windowLayer == 0
    }), AccessibilityTracker.distance(window.frame, snapshot.windowFrameAX) < 4,
    snapshot.windowFrameAX.insetBy(dx: -1, dy: -1).contains(snapshot.inputFrameAX) else {
      throw AutospeakError.captureUnavailable("Focused window moved, changed, or closed")
    }

    let filter = SCContentFilter(desktopIndependentWindow: window)
    let scale = CGFloat(filter.pointPixelScale)
    let frame = window.frame
    guard scale.isFinite, scale > 0, scale <= 8, (1...100_000).contains(frame.width), (1...100_000).contains(frame.height),
          let crop = CoordinateConverter.windowRelativePixelRect(
            forAXRect: snapshot.inputFrameAX, insideWindowAX: frame,
            imageWidthPixels: Int(frame.width * scale), imageHeightPixels: Int(frame.height * scale)
          )?.integral, crop.width >= 40, crop.height >= 1 else {
      throw AutospeakError.captureUnavailable("Unable to isolate composer bounds")
    }
    guard let (config, cropped) = Self.captureConfiguration(
      crop: crop, window: frame, scale: scale, composerOnly: composerOnly, empty: snapshot.isEmpty
    ) else {
      throw AutospeakError.captureUnavailable("Composer region outside the focused window.")
    }
    try Self.requireScreenAccess()
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    try Task.checkCancellation()
    try Self.requireScreenAccess()
    guard image.width == config.width, image.height == config.height else {
      throw AutospeakError.captureUnavailable("The window resolution changed.")
    }
    let area = cropped ? CGRect(x: 0, y: 0, width: image.width, height: image.height) : crop
    return WindowImage(image: image, frame: frame, crop: area, origin: crop.origin)
  }

  static func captureConfiguration(crop: CGRect, window: CGRect, scale: CGFloat, composerOnly: Bool, empty: Bool)
    -> (config: SCStreamConfiguration, cropped: Bool)?
  {
    guard scale.isFinite, scale > 0, scale <= 8, crop.width >= 40, crop.height >= 1,
          crop.integral == crop, window.minX.isFinite, window.minY.isFinite,
          (1...100_000).contains(window.width), (1...100_000).contains(window.height),
          CGRect(origin: .zero, size: CGSize(width: floor(window.width * scale),
                                             height: floor(window.height * scale))).contains(crop) else { return nil }
    let config = SCStreamConfiguration()
    config.ignoreShadowsSingleWindow = true
    config.showsCursor = false
    // Including child surfaces can change the capture origin when an Electron
    // window opens a popover. Bind the region to the host window alone. Older
    // systems without that switch use the existing in-memory window crop.
    if #available(macOS 14.2, *) {
      config.includeChildWindows = false
      if composerOnly {
        let region = !empty && crop.height >= 16
          ? CGRect(x: crop.maxX - 16, y: floor(crop.midY - 8), width: 16, height: 16)
          : crop
        config.sourceRect = region.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        config.width = Int(region.width)
        config.height = Int(region.height)
        return (config, true)
      }
    }
    config.width = Int(window.width * scale)
    config.height = Int(window.height * scale)
    return (config, false)
  }

  /// A cropped CGImage can keep the whole captured window alive. Copy the needed
  /// pixels into separate storage. During typing only a background swatch is needed.
  static func detachedPatch(from image: CGImage, crop: CGRect, empty: Bool) -> CGImage? {
    let region = empty ? crop : CGRect(x: crop.maxX - 10, y: crop.midY - 3, width: 6, height: 6)
    guard let source = image.cropping(to: region), source.width > 0, source.height > 0,
          let ctx = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
    return ctx.makeImage()
  }

  static func conversationBounds(content: CGRect, composer: CGRect, pane: CGRect?) -> CGRect? {
    // With no semantic pane, stay inside the composer's own column. A web area can
    // include the inbox, member list and account controls on either side.
    let column = pane ?? CGRect(x: composer.minX, y: content.minY, width: composer.width, height: content.height)
    let overlap = column.intersection(content)
    guard !overlap.isNull, overlap.width >= 40, overlap.minX <= composer.midX, overlap.maxX >= composer.midX else { return nil }
    let bottom = min(overlap.maxY, composer.minY - 2)
    guard bottom - overlap.minY >= 40 else { return nil }
    return CGRect(x: overlap.minX, y: overlap.minY, width: overlap.width, height: bottom - overlap.minY)
  }

  /// Start with an opaque blank image and copy only whole pixels inside
  /// approved bodies. Perform OCR and scaling on this result, never the raw pane.
  static func incomingImage(_ image: CGImage, topLeftRects: [CGRect]) -> CGImage? {
    let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    var clips: [CGRect] = []
    for rect in topLeftRects {
      guard let pixels = wholePixels(rect) else { return nil }
      let part = pixels.intersection(full)
      guard !part.isEmpty else { return nil }
      clips.append(CGRect(x: part.minX, y: full.height - part.maxY, width: part.width, height: part.height))
    }
    guard !clips.isEmpty, let context = CGContext(
      data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.setFillColor(gray: 0, alpha: 1)
    context.fill(full)
    context.setShouldAntialias(false)
    context.interpolationQuality = .none
    context.clip(to: clips)
    context.draw(image, in: full)
    return context.makeImage()
  }

  private static func encodeScaledPNG(_ image: CGImage, maxDimension: CGFloat) throws -> Data {
    let ratio = min(1, maxDimension / CGFloat(max(image.width, image.height)))
    let width = max(1, Int(CGFloat(image.width) * ratio))
    let height = max(1, Int(CGFloat(image.height) * ratio))
    guard let context = CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
      throw AutospeakError.captureUnavailable("Image allocation failed")
    }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil),
          let scaled = context.makeImage()
    else {
      throw AutospeakError.captureUnavailable("PNG unavailable")
    }
    CGImageDestinationAddImage(dest, scaled, nil)
    guard CGImageDestinationFinalize(dest) else {
      throw AutospeakError.captureUnavailable("PNG encoding failed")
    }
    return data as Data
  }
}
