import AppKit
import SwiftUI

/// An item provider can hand System Settings a staged copy in SwiftUI's drag cache.
/// Use a file URL on the dragging pasteboard, as when dragging from Finder.
struct ApplicationDrag: NSViewRepresentable {
  let url: URL
  var dragging: (Bool) -> Void = { _ in }

  func makeNSView(context: Context) -> Icon {
    let view = Icon()
    view.setAccessibilityElement(true)
    view.setAccessibilityRole(.image)
    view.setAccessibilityLabel("Autospeak app")
    view.setAccessibilityHelp("Drag into the app list in System Settings, or use Show in Finder.")
    return view
  }

  func updateNSView(_ view: Icon, context: Context) {
    view.url = url
    view.dragging = dragging
  }

  final class Icon: NSView, NSDraggingSource {
    var url: URL?
    var dragging: ((Bool) -> Void)?
    private var start: NSPoint?
    private static let artwork = AutospeakIcon.artwork(pixels: 192).map {
      NSImage(cgImage: $0, size: NSSize(width: 64, height: 64))
    }

    override func draw(_ dirtyRect: NSRect) {
      Self.artwork?.draw(in: bounds)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { start = nil }

    static func item(for url: URL) -> NSDraggingItem? {
      guard url.isFileURL, url.pathExtension == "app" else { return nil }
      let pasteboard = NSPasteboardItem()
      guard pasteboard.setString(url.absoluteString, forType: .fileURL) else { return nil }
      return NSDraggingItem(pasteboardWriter: pasteboard)
    }

    override func mouseDragged(with event: NSEvent) {
      let p = event.locationInWindow
      guard let start, hypot(p.x - start.x, p.y - start.y) > 3,
            let url, let item = Self.item(for: url), let image = Self.artwork else { return }
      self.start = nil
      item.setDraggingFrame(bounds, contents: image)
      dragging?(true)
      beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
      context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
      dragging?(false)
    }
  }
}
