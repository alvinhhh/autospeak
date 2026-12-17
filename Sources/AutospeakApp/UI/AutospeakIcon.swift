import SwiftUI

/// Shared by the settings window and the bundle's icon renderer.
struct AutospeakIcon: View {
  var body: some View {
    Canvas { context, size in
      context.scaleBy(x: size.width / 96, y: size.height / 96)
      let tile = Path(roundedRect: CGRect(x: 0, y: 0, width: 96, height: 96), cornerRadius: 22, style: .continuous)
      let start = Color(red: 0.61, green: 0.43, blue: 1)
      let middle = Color(red: 0.4, green: 0.27, blue: 0.93)
      let end = Color(red: 0.2, green: 0.13, blue: 0.64)
      context.fill(tile, with: .linearGradient(Gradient(colors: [start, middle, end]),
                                               startPoint: CGPoint(x: 16, y: 2), endPoint: CGPoint(x: 80, y: 98)))
      context.clip(to: tile)
      context.stroke(tile, with: .color(.white.opacity(0.29)), lineWidth: 2)
      var bubble = Path(roundedRect: CGRect(x: 15, y: 21, width: 66, height: 49), cornerRadius: 16, style: .continuous)
      bubble.move(to: CGPoint(x: 30, y: 66))
      bubble.addLine(to: CGPoint(x: 47, y: 65))
      bubble.addQuadCurve(to: CGPoint(x: 26, y: 79), control: CGPoint(x: 38, y: 78))
      bubble.addQuadCurve(to: CGPoint(x: 30, y: 66), control: CGPoint(x: 30, y: 74))
      bubble.closeSubpath()
      context.drawLayer { layer in
        layer.addFilter(.shadow(color: end.opacity(0.38), radius: 2, y: 3))
        layer.fill(bubble, with: .color(.white))
      }
      let ink = GraphicsContext.Shading.linearGradient(Gradient(colors: [middle, end]),
                                                      startPoint: CGPoint(x: 27, y: 30), endPoint: CGPoint(x: 60, y: 56))
      for rect in [CGRect(x: 27, y: 35, width: 42, height: 6),
                   CGRect(x: 27, y: 50, width: 21, height: 6),
                   CGRect(x: 54, y: 45, width: 4, height: 16)] {
        context.fill(Path(roundedRect: rect, cornerRadius: 3), with: ink)
      }
    }
  }
}
