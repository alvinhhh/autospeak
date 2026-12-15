import AppKit
import AutospeakCore
import Darwin

private func writePNGExclusively(_ data: Data, to url: URL) throws {
  let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
  guard fd >= 0 else {
    throw AutospeakError.invalidGeometry("Refusing to overwrite existing or symlinked output file: \(url.lastPathComponent)")
  }
  let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  try handle.write(contentsOf: data)
}

private struct Fixture: WindowContextCapturing, TextInserting {
  let image: CGImage
  func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws
    -> CapturedWindowContext
  {
    .init(transcript: "Are you free for coffee tomorrow?", composerBackgroundPatch: image)
  }
  func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool { false }
}
@MainActor enum VisualSimulationHarness {
  static let size = CGSize(width: 640, height: 52)
  static func draw(_ body: () -> Void, height: Int = 52) throws -> CGImage {
    guard
      let ctx = CGContext(
        data: nil, width: 1280, height: height * 2, bitsPerComponent: 8, bytesPerRow: 5120,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw AutospeakError.invalidGeometry("Bitmap allocation") }
    ctx.scaleBy(x: 2, y: 2)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    body()
    NSGraphicsContext.restoreGraphicsState()
    guard let image = ctx.makeImage() else {
      throw AutospeakError.invalidGeometry("Missing bitmap")
    }
    return image
  }
  static func scene(_ app: SupportedChatApp, placeholder: String?, caret: Bool = true) throws
    -> CGImage
  {
    try draw {
      let box = CGRect(origin: .zero, size: size)
      NSColor(white: 0.075, alpha: 1).setFill()
      box.fill()
      let shape = NSBezierPath(
        roundedRect: box.insetBy(dx: 1, dy: 1), xRadius: app == .discord ? 10 : 25,
        yRadius: app == .discord ? 10 : 25)
      if app == .messages {
        NSGradient(
          starting: NSColor(white: 0.17, alpha: 1), ending: NSColor(white: 0.31, alpha: 1))?.draw(
            in: shape, angle: 90)
        NSColor(white: 0.65, alpha: 0.7).setStroke()
        shape.stroke()
      } else {
        let rgb = app == .discord ? [34, 35, 39] : [11, 13, 17]
        NSColor(
          srgbRed: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255,
          alpha: 1
        ).setFill()
        shape.fill()
      }
      func icon(_ name: String, _ x: CGFloat) {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.draw(
          in: CGRect(x: x, y: 17, width: 18, height: 18))
      }
      if app != .messages { icon(app == .discord ? "plus.circle.fill" : "face.smiling", 12) }
      let icons =
        app == .discord
        ? ["gift", "text.rectangle", "square.on.square", "face.smiling"]
        : app == .messages ? ["mic.fill"] : ["mic", "photo", "heart"]
      for (i, name) in icons.reversed().enumerated() { icon(name, CGFloat(606 - i * 26)) }
      if caret {
        NSColor.systemBlue.setFill()
        CGRect(x: 40, y: 15, width: 1, height: 22).fill()
      }
      if let placeholder {
        (placeholder as NSString).draw(
          at: CGPoint(x: 46, y: 16),
          withAttributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.lightGray,
          ])
      }
    }
  }
  static func bytes(_ image: CGImage) throws -> [UInt8] {
    var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
    try pixels.withUnsafeMutableBytes { data in
      guard
        let ctx = CGContext(
          data: data.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { throw AutospeakError.invalidGeometry("Pixel read") }
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return pixels
  }
  static func run(_ directory: URL) async throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var rows = [[String: Any]]()
    for (app, id, label) in [
      (SupportedChatApp.discord, "com.hnc.Discord", "Message #general"),
      (.messages, "com.apple.MobileSMS", "iMessage"),
      (.instagram, "com.google.Chrome", "Message..."),
    ] {
      let before = try scene(app, placeholder: label)
      let clean = try scene(app, placeholder: nil)
      let fixture = Fixture(image: before)
      let engine = PlaceholderMaskEngine()
      let c = AutospeakCoordinator(
        backend: MockSuggestionBackend(), capturer: fixture, inserter: fixture)
      let box = CGRect(origin: .zero, size: size)
      let s = FocusedComposerSnapshot(
        bundleIdentifier: id, appName: app.displayName, windowTitle: app.displayName,
        browserURL: app == .instagram ? "https://www.instagram.com/direct/" : nil,
        windowFrameAX: box, inputFrameAX: box,
        caretFrameAX: CGRect(x: 40, y: 15, width: 1, height: 22), axRole: "AXTextArea",
        isSecureField: false, isEmpty: true, placeholderValue: label)
      await c.handleFocusUpdate(s)
      await c.handleKeyEvent(.keyR(modifiers: .option))
      guard let ghost = c.activeGhostText, let patch = c.latestComposerPatch else {
        throw AutospeakError.invalidGeometry("Mock suggestion unavailable")
      }
      let plan = try engine.buildRenderPlan(
        snapshot: s, app: app, profile: overlayProfile(for: app),
        displays: [.init(id: 1, appKitFrame: box, scaleFactor: 2, isPrimary: true)],
        composerPatchImage: patch)
      let rendered = try engine.renderOverlayImageDetailed(
        plan: plan, ghostText: ghost, composerPatchImage: patch)
      let overlay = rendered.image
      let hasHint = rendered.tabHintFrame.map { plan.textRectLocal.contains($0) } == true
      let after = try engine.compositeOverlay(overlay, onto: before, at: .zero)
      let reference = try engine.compositeOverlay(overlay, onto: clean, at: .zero)
      let comparison = try draw(
        {
          NSImage(cgImage: before, size: size).draw(in: CGRect(x: 0, y: 52, width: 640, height: 52))
          NSImage(cgImage: after, size: size).draw(in: box)
        }, height: 104)
      for (suffix, img) in [
        ("before", before), ("after_ghost", after), ("composite_comparison", comparison),
      ] {
        guard let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
        else { throw AutospeakError.invalidGeometry("PNG encoding") }
        try writePNGExclusively(
          png,
          to: directory.appendingPathComponent(app.rawValue + "_" + suffix + ".png"))
      }
      let a = try bytes(before)
      let b = try bytes(after)
      let r = try bytes(reference)
      let base = try bytes(clean)
      var squared = 0.0
      var samples = 0
      var protectedDelta = 0
      var ghostPixels = 0
      for i in stride(from: 0, to: a.count, by: 4) {
        let x = (i / 4) % before.width
        for ch in 0..<3 {
          let j = i + ch
          if a[j] != base[j] {
            squared += pow(Double(b[j]) - Double(r[j]), 2)
            samples += 1
          }
          if x < 84 || x >= 2 * Int(plan.textRectLocal.maxX) {
            protectedDelta = max(protectedDelta, abs(Int(a[j]) - Int(b[j])))
          }
          if a[j] == base[j] && abs(Int(b[j]) - Int(base[j])) > 16 { ghostPixels += 1 }
        }
      }
      let rms = sqrt(squared / Double(max(1, samples)))
      rows.append([
        "app": app.rawValue, "erasureRMS": rms, "protectedMaxDelta": protectedDelta,
        "ghostChangedChannels": ghostPixels, "tabHintDrawn": hasHint,
        "passed": samples > 0 && rms < 3 && protectedDelta <= 1 && ghostPixels > 50 &&
          rendered.didDrawText && !rendered.wasTruncated && hasHint,
      ])
    }
    print(
      String(
        decoding: try JSONSerialization.data(
          withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
    guard rows.allSatisfy({ $0["passed"] as? Bool == true }) else {
      throw AutospeakError.invalidGeometry("Simulation assertion failed")
    }
  }
}
