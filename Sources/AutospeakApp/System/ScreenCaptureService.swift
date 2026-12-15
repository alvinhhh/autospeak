import AutospeakCore
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import Vision

final class ScreenCaptureService: WindowContextCapturing, Sendable {
  private let privacy = PrivacyGuard()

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
    guard hasScreenRecordingPermission() else {
      throw AutospeakError.captureUnavailable("Screen Recording permission required")
    }
    guard let windowID = snapshot.windowID else {
      throw AutospeakError.captureUnavailable("Unambiguous focused window identity required")
    }
    guard let contentFrameAX = snapshot.contentFrameAX else {
      throw AutospeakError.captureUnavailable("Verified conversation container bounds required")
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

    guard let composerCrop = CoordinateConverter.windowRelativePixelRect(
      forAXRect: snapshot.inputFrameAX,
      insideWindowAX: window.frame,
      imageWidthPixels: image.width,
      imageHeightPixels: image.height
    ),
    let contentCrop = CoordinateConverter.windowRelativePixelRect(
      forAXRect: contentFrameAX,
      insideWindowAX: window.frame,
      imageWidthPixels: image.width,
      imageHeightPixels: image.height
    ),
    composerCrop.width >= 40
    else {
      throw AutospeakError.captureUnavailable("Unable to isolate conversation pane from composer bounds")
    }

    // Expand horizontally by composer pill icon margins (left '+'/'☺' ~48pt, right mic/emoji/heart ~130pt)
    // clamped strictly inside contentCrop so left/right message bubbles in Messages & Instagram are never chopped off.
    let pixelScale = max(1, CGFloat(image.width) / max(1, window.frame.width))
    let leftMarginPx = 48 * pixelScale
    let rightMarginPx = 130 * pixelScale
    let expandedMinX = max(contentCrop.minX, composerCrop.minX - leftMarginPx)
    let expandedMaxX = min(contentCrop.maxX, composerCrop.maxX + rightMarginPx)
    let intersection = CGRect(
      x: expandedMinX,
      y: 0,
      width: max(0, expandedMaxX - expandedMinX),
      height: max(0, composerCrop.minY)
    ).intersection(contentCrop)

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
    if includePNGData, !indexedBoxes.isEmpty {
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
      screenshotPNGData: png,
      composerBackgroundPatch: image.cropping(to: composerCrop),
      composerCropOriginInWindowPixels: composerCrop.origin
    )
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
