import AutospeakCore
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import Vision

final class ScreenCaptureService: WindowContextCapturing, Sendable {
  private let privacy = PrivacyGuard()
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
    guard hasScreenRecordingPermission() else {
      throw AutospeakError.captureUnavailable("Screen Recording permission required")
    }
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
    let allowed = wantsImage && reading.pane != nil && page?.reachedReadLimit == false
      ? reading.regions.allowed : []
    let attach = !allowed.isEmpty
    if let page, !needsPatch, !attach {
      return CapturedWindowContext(transcript: "", page: page)
    }

    let shot: WindowImage
    if page != nil, let cropped = try await appearance {
      shot = cropped
    } else {
      shot = try await capture(snapshot, windowID: windowID, composerOnly: requiresSender && !attach)
    }
    try Task.checkCancellation()
    let image = shot.image
    let patch = Self.detachedPatch(from: image, crop: shot.crop, empty: snapshot.isEmpty)
    // A screenshot cannot obey a time window when the visible page also contains
    // older messages. Restrict opt-in Details images to visible-only mode.
    if let page, !attach {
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
          let intersection = CoordinateConverter.windowRelativePixelRect(
            forAXRect: pane, insideWindowAX: shot.frame,
            imageWidthPixels: image.width, imageHeightPixels: image.height)
    else { throw AutospeakError.captureUnavailable("Conversation pane unavailable.") }

    let minX = ceil(intersection.minX)
    let minY = ceil(intersection.minY)
    let maxX = floor(intersection.maxX)
    let maxY = floor(intersection.maxY)
    let inwardRect = CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))

    guard !intersection.isNull,
          inwardRect.width >= 40,
          inwardRect.height >= 40,
          let paneImage = image.cropping(to: inwardRect)
    else {
      throw AutospeakError.captureUnavailable("Conversation container above composer is empty or ambiguous")
    }

    let conversationImage: CGImage
    if attach {
      // The chat can move between the AX read and the window capture. Repeat
      // the read with the same clock and reject a shifted or replaced layout.
      let fresh = try reader.read()
      let rects = allowed.compactMap { body -> CGRect? in
        guard let pixels = CoordinateConverter.windowRelativePixelRect(
          forAXRect: body, insideWindowAX: shot.frame,
          imageWidthPixels: image.width, imageHeightPixels: image.height) else { return nil }
        return pixels.offsetBy(dx: -inwardRect.minX, dy: -inwardRect.minY)
      }
      guard reading.matchesImageSource(fresh),
            let isolated = Self.incomingImage(paneImage, topLeftRects: rects) else {
        return CapturedWindowContext(transcript: "", page: fresh.page ?? ConversationPage(messages: []),
                                     composerBackgroundPatch: patch, composerCropOriginInWindowPixels: shot.origin)
      }
      conversationImage = isolated
    } else {
      conversationImage = paneImage
    }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    try VNImageRequestHandler(cgImage: conversationImage).perform([request])
    let observations = (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }

    var joined = ""
    var indexedBoxes: [(range: NSRange, box: CGRect)] = []
    for obs in observations {
      guard let text = obs.topCandidates(1).first?.string, !text.isEmpty else { continue }
      if !joined.isEmpty { joined.append("\n") }
      let start = (joined as NSString).length
      joined.append(text)
      let len = (text as NSString).length
      indexedBoxes.append((NSRange(location: start, length: len), obs.boundingBox))
    }

    var png: Data?
    // Fail closed: never attach a screenshot when Vision recognized zero usable observations (cannot verify no secrets exist).
    if attach, !indexedBoxes.isEmpty {
      let sensitiveRanges = privacy.sensitiveRanges(in: joined)
      let fullRect = CGRect(x: 0, y: 0, width: conversationImage.width, height: conversationImage.height)
      var redactionRects: [CGRect] = []
      var allRangesLocalized = true
      for secretRange in sensitiveRanges {
        var matchedAnyValidBox = false
        for entry in indexedBoxes where NSIntersectionRange(entry.range, secretRange).length > 0 {
          let pixelRect = CGRect(
            x: entry.box.minX * CGFloat(conversationImage.width),
            y: entry.box.minY * CGFloat(conversationImage.height),
            width: entry.box.width * CGFloat(conversationImage.width),
            height: entry.box.height * CGFloat(conversationImage.height)
          ).insetBy(dx: -6, dy: -4).intersection(fullRect)
          if !pixelRect.isNull && pixelRect.width >= 2 && pixelRect.height >= 2 {
            redactionRects.append(pixelRect)
            matchedAnyValidBox = true
          }
        }
        if !matchedAnyValidBox {
          allRangesLocalized = false
          break
        }
      }
      if allRangesLocalized {
        let redactedConversation = try renderRedactedPNGImage(
          from: conversationImage,
          redactionRects: redactionRects
        )
        png = try encodeScaledPNG(redactedConversation, maxDimension: 1600)
      }
    }

    RuntimeDiagnostics.record("Capture", joined.isEmpty ? "No text recognized above the composer." : "Window capture and OCR succeeded", issue: joined.isEmpty)
    return CapturedWindowContext(
      transcript: joined,
      page: reading.page,
      screenshotPNGData: png,
      screenshotIsIncomingOnly: attach && png != nil,
      composerBackgroundPatch: patch,
      composerCropOriginInWindowPixels: shot.origin
    )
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
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    try Task.checkCancellation()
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
    let clips = topLeftRects.compactMap { rect -> CGRect? in
      guard !rect.isEmpty, !rect.isInfinite, rect.origin.x.isFinite, rect.origin.y.isFinite,
            rect.width.isFinite, rect.height.isFinite else { return nil }
      let part = rect.intersection(full)
      let x = ceil(part.minX), y = ceil(part.minY)
      let right = floor(part.maxX), bottom = floor(part.maxY)
      guard !part.isEmpty, right > x, bottom > y else { return nil }
      return CGRect(x: x, y: full.height - bottom, width: right - x, height: bottom - y)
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

  private func renderRedactedPNGImage(from image: CGImage, redactionRects: [CGRect]) throws -> CGImage {
    guard !redactionRects.isEmpty else { return image }
    guard let context = CGContext(
      data: nil,
      width: image.width,
      height: image.height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
      throw AutospeakError.captureUnavailable("Redaction bitmap allocation failed")
    }
    let fullRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    context.draw(image, in: fullRect)
    context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    for rect in redactionRects {
      context.fill(rect)
    }
    guard let redacted = context.makeImage() else {
      throw AutospeakError.captureUnavailable("Redacted image creation failed")
    }
    return redacted
  }

  private func encodeScaledPNG(_ image: CGImage, maxDimension: CGFloat) throws -> Data {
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
