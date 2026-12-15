import AppKit
import AutospeakCore
import Carbon

/// Recheck the focused field immediately before an edit and verify its value afterward.
/// No synthetic keystrokes, clipboard changes or send actions.
@MainActor
final class TextInsertionService: TextInserting {
  private weak var tracker: AccessibilityTracker?
  private let acceptedKey: AcceptedKeyText?
  private var isInserting = false

  init(tracker: AccessibilityTracker, acceptedKey: AcceptedKeyText? = nil) {
    self.acceptedKey = acceptedKey
    self.tracker = tracker
  }

  func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
    guard !isInserting else { return false }
    isInserting = true
    defer { isInserting = false }

    let clean = DraftCompletion.cleanInsertion(text, continuing: snapshot.draft != nil)
    guard !clean.isEmpty,
          snapshot.canSuggestInline, snapshot.hasKeyboardFocus,
          !snapshot.isSecureField,
          !snapshot.isPrivateWindow,
          !IsSecureEventInputEnabled(),
          let tracker,
          let field = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: true)
    else { return false }

    // Direct AXValue changes can leave a web editor's document out of sync with
    // its internal model. Prefer the accepting key's original input path.
    let expected = (snapshot.draft ?? "") + clean
    let strategies: [String] = snapshot.axRole == "AXTextArea" || snapshot.browserURL != nil
      ? [kAXSelectedTextAttribute]
      : [kAXValueAttribute, kAXSelectedTextAttribute]
    for key in strategies {
      if key != strategies.first {
        guard let verified = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: true),
              CFEqual(verified, field) else { return false }
      }
      let selection = AccessibilityTracker.selection(field)
      if let draft = snapshot.draft {
        guard let selection, let live = AccessibilityTracker.attr(field, "AXValue") as? String,
              AccessibilityTracker.draftText(live, selection: selection, web: snapshot.axRole == "AXTextArea") == draft
        else { return false }
      } else if let selection, selection.length != 0 {
        return false
      }
      if let acceptedKey {
        guard snapshot.axRole == "AXTextArea", key == kAXSelectedTextAttribute,
              let selection, selection.length == 0,
              acceptedKey.authorize(clean, processID: snapshot.processID) else { return false }
      } else {
        let insertion = key == kAXSelectedTextAttribute ? clean : expected
        guard AXUIElementSetAttributeValue(field, key as CFString, insertion as CFString) == .success else { continue }
      }
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
      guard let live = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: false),
            CFEqual(live, field) else { return false }
      let value = AccessibilityTracker.attr(field, "AXValue") as? String
      if value == expected || (snapshot.axRole == "AXTextArea" && value == expected + "\n") {
        if key == kAXValueAttribute, snapshot.draft != nil {
          var end = CFRange(location: expected.utf16.count, length: 0)
          if let range = AXValueCreate(.cfRange, &end) {
            AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, range)
          }
        }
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
