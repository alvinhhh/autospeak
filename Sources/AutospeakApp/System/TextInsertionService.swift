import AppKit
import AutospeakCore
import Carbon

/// Performs strictly element-bound Accessibility insertion into the exact verified `AXUIElement`.
/// NEVER touches `NSPasteboard.general`, NEVER posts process-wide `CGEvent`s (`postToPid`), and NEVER sends Return/Enter.
/// If a composer does not support element-bound AX writing, returns `false` so Details preserves the reply for explicit user Copy.
@MainActor
final class TextInsertionService: TextInserting {
  private weak var tracker: AccessibilityTracker?
  private var isInserting = false

  init(tracker: AccessibilityTracker) {
    self.tracker = tracker
  }

  func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
    guard !isInserting else { return false }
    isInserting = true
    defer { isInserting = false }

    let clean = PromptSanitizer.sanitizeSingleLinePreserveEmoji(text)
    guard !clean.isEmpty,
          snapshot.isEmpty,
          !snapshot.isSecureField,
          !snapshot.isPrivateWindow,
          !IsSecureEventInputEnabled(),
          let tracker,
          let field = tracker.resolveVerifiedElement(for: snapshot, requireEmpty: true)
    else { return false }

    // Never write kAXValueAttribute directly onto Electron/Chromium contenteditable AXTextAreas (e.g., Discord Slate.js),
    // which can desync the editor's internal model and break Backspace; use kAXSelectedTextAttribute there instead.
    let strategies: [String] = snapshot.axRole == "AXTextArea"
      ? [kAXSelectedTextAttribute]
      : [kAXValueAttribute, kAXSelectedTextAttribute]
    for key in strategies {
      guard let verified = tracker.resolveVerifiedElement(for: snapshot, requireEmpty: true),
            CFEqual(verified, field) else { return false }
      if key == kAXSelectedTextAttribute {
        var selection = CFRange()
        if let raw = AccessibilityTracker.attr(field, "AXSelectedTextRange") {
          guard CFGetTypeID(raw) == AXValueGetTypeID(),
                AXValueGetValue(raw as! AXValue, .cfRange, &selection),
                selection.length == 0 else { return false }
        }
      }
      guard AXUIElementSetAttributeValue(field, key as CFString, clean as CFString) == .success else { continue }
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
      guard let live = tracker.resolveVerifiedElement(for: snapshot, requireEmpty: false),
            CFEqual(live, field) else { return false }
      let value = AccessibilityTracker.attr(field, "AXValue") as? String
      if value == clean || (snapshot.axRole == "AXTextArea" && value == clean + "\n") {
        RuntimeDiagnostics.record("Insertion", "Draft insertion verified")
        return true
      }
    }

    RuntimeDiagnostics.record("Insertion", "The composer did not confirm insertion. Use Copy in Details.", issue: true)
    // Fail closed: do not post process-wide keyboard events or touch the user's clipboard.
    // Coordinator preserves the exact reply in Details for explicit one-click Copy.
    return false
  }
}
