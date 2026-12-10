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

    // Strategy 1: Direct element-bound AXValue assignment.
    if AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, clean as CFString) == .success,
       AccessibilityTracker.attr(field, "AXValue") as? String == clean
    {
      return true
    }

    // Re-verify the exact AXUIElement is still focused & empty before trying AXSelectedText.
    guard let verifiedField = tracker.resolveVerifiedElement(for: snapshot, requireEmpty: true),
          CFEqual(verifiedField, field)
    else { return false }

    // Strategy 2: Direct element-bound AXSelectedText insertion (strictly bound to `field`, cannot land in another control).
    if AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, clean as CFString) == .success {
      if let value = AccessibilityTracker.attr(field, "AXValue") as? String, value == clean {
        return true
      }
      if let count = AccessibilityTracker.attr(field, "AXNumberOfCharacters") as? Int, count == clean.utf16.count {
        return true
      }
    }

    // Fail closed: do not post process-wide keyboard events or touch the user's clipboard.
    // Coordinator preserves the exact reply in Details for explicit one-click Copy.
    return false
  }
}
