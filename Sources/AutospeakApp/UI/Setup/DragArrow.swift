import SwiftUI

/// Points are in SwiftUI coordinates. The moving icon and arrow use the same curve.
struct DragCurve: Equatable {
  let start: CGPoint
  let control: CGPoint
  let end: CGPoint

  init(from start: CGPoint, to end: CGPoint, lift: CGFloat) {
    self.start = start
    self.end = end
    control = CGPoint(x: (start.x + end.x) / 2, y: min(start.y, end.y) - lift)
  }

  func point(_ t: CGFloat) -> CGPoint {
    let s = 1 - t
    return CGPoint(x: s * s * start.x + 2 * s * t * control.x + t * t * end.x,
                   y: s * s * start.y + 2 * s * t * control.y + t * t * end.y)
  }

  func arrow(head: CGFloat) -> Path {
    var path = Path()
    path.move(to: start)
    path.addQuadCurve(to: end, control: control)
    let angle = atan2(end.y - control.y, end.x - control.x)
    for offset in [-0.57, 0.57] as [CGFloat] {
      path.move(to: end)
      path.addLine(to: CGPoint(x: end.x - head * cos(angle + offset),
                               y: end.y - head * sin(angle + offset)))
    }
    return path
  }
}

private struct MovingIcon: View, Animatable {
  nonisolated var progress: CGFloat
  let curve: DragCurve
  let size: CGFloat

  nonisolated var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  var body: some View {
    let t = min(1, max(0, (progress - 0.12) / 0.68))
    let position = curve.point(t * t * (3 - 2 * t))
    AutospeakIcon()
      .frame(width: size, height: size)
      .overlay(alignment: .bottomTrailing) {
        Image(systemName: "cursorarrow").font(.system(size: size * 0.52, weight: .semibold))
          .foregroundStyle(.white).shadow(color: .black, radius: 1.2)
          .offset(x: size * 0.17, y: size * 0.21)
      }
      .shadow(color: .black.opacity(0.28), radius: 4, y: 2)
      .position(position)
      .opacity(max(0, min(1, progress * 10, (0.95 - progress) * 8)))
  }
}

struct DragArrow: View {
  let curve: DragCurve
  var large = false
  var dragging = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var progress: CGFloat = 0

  var body: some View {
    let line = curve.arrow(head: large ? 16 : 10)
    ZStack {
      if large {
        line.stroke(.white.opacity(0.95), style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
          .shadow(color: .black.opacity(0.30), radius: 3, y: 1)
      }
      line.stroke(large ? Color.autospeakFill : Color.autospeak,
                  style: StrokeStyle(lineWidth: large ? 3.8 : 2.5, lineCap: .round, lineJoin: .round))
      if !reduceMotion && !dragging {
        MovingIcon(progress: progress, curve: curve, size: large ? 36 : 24)
      }
    }
    .accessibilityHidden(true)
    .allowsHitTesting(false)
    .onAppear {
      guard !reduceMotion, !dragging else { return }
      withAnimation(.linear(duration: large ? 2.4 : 2.1).repeatCount(3, autoreverses: false)) {
        progress = 1
      }
    }
  }
}
