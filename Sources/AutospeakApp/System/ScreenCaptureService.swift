import AutospeakCore
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import Vision

final class ScreenCaptureService: WindowContextCapturing, Sendable {
  private let privacy = PrivacyGuard()
  private let tracker: AccessibilityTracker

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
    guard let anchor = await tracker.conversationAnchor(for: snapshot) else {
      throw AutospeakError.captureUnavailable("The active conversation changed.")
    }
    let reading = try ConversationReader(anchor: anchor, snapshot: snapshot).read()
    if let page = reading.page, !needsPatch, !includePNGData {
      return CapturedWindowContext(transcript: "", page: page)
    }

    let content = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: true)
    guard let window = content.windows.first(where: {
      $0.windowID == windowID &&
      $0.owningApplication?.processID == snapshot.processID &&
      $0.windowLayer == 0
    }),
    AccessibilityTracker.distance(window.frame, snapshot.windowFrameAX) < 4
    else {
      throw AutospeakError.captureUnavailable("Focused window moved, changed, or closed")
    }

    let filter = SCContentFilter(desktopIndependentWindow: window)
    let config = SCStreamConfiguration()
    config.ignoreShadowsSingleWindow = true
    config.showsCursor = false
    config.width = Int(window.frame.width * CGFloat(filter.pointPixelScale))
    config.height = Int(window.frame.height * CGFloat(filter.pointPixelScale))
    let image = try await SCScreenshotManager.captureImage(
      contentFilter: filter, configuration: config)
    try Task.checkCancellation()

    guard let composerCrop = CoordinateConverter.windowRelativePixelRect(
      forAXRect: snapshot.inputFrameAX,
      insideWindowAX: window.frame,
      imageWidthPixels: image.width,
      imageHeightPixels: image.height
    ),
    composerCrop.width >= 40, snapshot.windowFrameAX.insetBy(dx: -1, dy: -1).contains(snapshot.inputFrameAX)
    else {
      throw AutospeakError.captureUnavailable("Unable to isolate conversation pane from composer bounds")
    }

    let patch = Self.detachedPatch(from: image, crop: composerCrop, empty: snapshot.isEmpty)
    // A screenshot cannot obey a time window when the visible page also contains
    // older messages. Restrict opt-in Details images to visible-only mode.
    let attach = includePNGData && anchor.settings.window == 0 && reading.pane != nil
    if let page = reading.page, !attach {
      switch anchor.app {
      case .messages: RuntimeDiagnostics.record("Capture", "Read Messages transcript")
      case .discord: RuntimeDiagnostics.record("Capture", "Read Discord channel messages")
      case .instagram: RuntimeDiagnostics.record("Capture", "Read Instagram Direct messages")
      default: break
      }
      return CapturedWindowContext(transcript: "", page: page, composerBackgroundPatch: patch,
                                   composerCropOriginInWindowPixels: composerCrop.origin)
    }
    guard let pane = Self.conversationBounds(content: contentFrameAX, composer: snapshot.inputFrameAX, pane: reading.pane),
          let intersection = CoordinateConverter.windowRelativePixelRect(
            forAXRect: pane, insideWindowAX: window.frame,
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
          let conversationImage = image.cropping(to: inwardRect)
    else {
      throw AutospeakError.captureUnavailable("Conversation container above composer is empty or ambiguous")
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
      composerBackgroundPatch: patch,
      composerCropOriginInWindowPixels: composerCrop.origin
    )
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
