import SwiftUI

/// A static tile needs no live Metal-backed canvas. Draw at Retina resolution
/// once per process, and at the requested output size when building the app.
struct AutospeakIcon: View {
  private static let tile = artwork(pixels: 192)
  private let image: CGImage?

  init() { image = Self.tile }
  init(pixels: Int) { image = Self.artwork(pixels: pixels) }

  var body: some View {
    if let image {
      Image(decorative: image, scale: 1).resizable().interpolation(.high)
    } else {
      Image(systemName: "text.bubble.fill").resizable().scaledToFit()
    }
  }

  static func artwork(pixels: Int) -> CGImage? {
    guard pixels > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    let scale = CGFloat(pixels) / 96
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    let start = CGColor(red: 0.61, green: 0.43, blue: 1, alpha: 1)
    let middle = CGColor(red: 0.4, green: 0.27, blue: 0.93, alpha: 1)
    let end = CGColor(red: 0.2, green: 0.13, blue: 0.64, alpha: 1)
    guard let fill = CGGradient(colorsSpace: space, colors: [start, middle, end] as CFArray, locations: nil),
          let ink = CGGradient(colorsSpace: space, colors: [middle, end] as CFArray, locations: nil) else { return nil }
    let extend: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    let tile = Path(roundedRect: CGRect(x: 0, y: 0, width: 96, height: 96), cornerRadius: 22, style: .continuous)
    context.addPath(tile.cgPath)
    context.clip()
    context.drawLinearGradient(fill, start: CGPoint(x: 16, y: 2), end: CGPoint(x: 80, y: 98), options: extend)
    context.setStrokeColor(CGColor(gray: 1, alpha: 0.29))
    context.setLineWidth(2)
    context.addPath(tile.cgPath)
    context.strokePath()

    var bubble = Path(roundedRect: CGRect(x: 15, y: 21, width: 66, height: 49), cornerRadius: 16, style: .continuous)
    bubble.move(to: CGPoint(x: 30, y: 66))
    bubble.addLine(to: CGPoint(x: 47, y: 65))
    bubble.addQuadCurve(to: CGPoint(x: 26, y: 79), control: CGPoint(x: 38, y: 78))
    bubble.addQuadCurve(to: CGPoint(x: 30, y: 66), control: CGPoint(x: 30, y: 74))
    bubble.closeSubpath()
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -3 * scale), blur: 2 * scale, color: end.copy(alpha: 0.38))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.addPath(bubble.cgPath)
    context.fillPath()
    context.restoreGState()

    for rect in [CGRect(x: 27, y: 35, width: 42, height: 6),
                 CGRect(x: 27, y: 50, width: 21, height: 6),
                 CGRect(x: 54, y: 45, width: 4, height: 16)] {
      context.addPath(Path(roundedRect: rect, cornerRadius: 3).cgPath)
    }
    context.clip()
    context.drawLinearGradient(ink, start: CGPoint(x: 27, y: 30), end: CGPoint(x: 60, y: 56), options: extend)
    return context.makeImage()
  }
}
