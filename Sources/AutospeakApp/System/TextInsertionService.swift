import AppKit
import AutospeakCore
import Carbon

/// Recheck the focused field immediately before an edit and verify its value afterward.
/// No synthetic keystrokes, clipboard changes or send actions.
@MainActor
final class TextInsertionService: TextInserting {
  private weak var tracker: AccessibilityTracker?
  private let acceptedKey: AcceptedKeyText?
  private let editor: SupportedChatApp?
  private var isInserting = false

  init(tracker: AccessibilityTracker, acceptedKey: AcceptedKeyText? = nil, editor: SupportedChatApp? = nil) {
    self.acceptedKey = acceptedKey
    self.editor = editor
    self.tracker = tracker
  }

  func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
    await insertAndCheck(text, into: snapshot) == .verified
  }

  func insertAndCheck(_ text: String, into snapshot: FocusedComposerSnapshot) async -> InsertionResult {
    guard !isInserting else { return .failed }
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
    else { return .failed }

    // Direct AXValue changes can leave a web editor's document out of sync with
    // its internal model. Prefer the accepting key's original input path.
    let expected = (snapshot.draft ?? "") + clean
    let strategies: [String] = snapshot.axRole == "AXTextArea" || snapshot.browserURL != nil
      ? [kAXSelectedTextAttribute]
      : [kAXValueAttribute, kAXSelectedTextAttribute]
    for key in strategies {
      if key != strategies.first {
        guard let verified = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: true),
              CFEqual(verified, field) else { return .failed }
      }
      let selection = AccessibilityTracker.selection(field)
      if let draft = snapshot.draft {
        guard let selection, let live = AccessibilityTracker.attr(field, "AXValue") as? String,
              AccessibilityTracker.draftText(live, selection: selection, web: snapshot.axRole == "AXTextArea") == draft
        else { return .failed }
      } else if let selection, selection.length != 0 {
        return .failed
      }
      if let acceptedKey {
        guard snapshot.axRole == "AXTextArea", key == kAXSelectedTextAttribute,
              let selection, selection.length == 0,
              acceptedKey.authorize(clean, processID: snapshot.processID) else { return .failed }
        if editor == .discord {
          let result = await Self.checkDiscordEdit(expected: expected, draft: snapshot.draft, key: acceptedKey) {
            guard let live = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: false),
                  CFEqual(live, field) else { return nil }
            return AccessibilityTracker.attr(live, "AXValue") as? String ?? ""
          }
          switch result {
          case .verified: RuntimeDiagnostics.record("Insertion", "Draft insertion verified")
          case .editorChanged: RuntimeDiagnostics.record("Insertion", "Discord changed the draft after the approved key")
          case .failed: RuntimeDiagnostics.record("Insertion", "Discord did not confirm the edit", issue: true)
          }
          return result
        }
      } else {
        let insertion = key == kAXSelectedTextAttribute ? clean : expected
        guard AXUIElementSetAttributeValue(field, key as CFString, insertion as CFString) == .success else { continue }
      }
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return .failed }
      guard let live = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: false),
            CFEqual(live, field) else { return .failed }
      let value = AccessibilityTracker.attr(field, "AXValue") as? String
      if value == expected || (snapshot.axRole == "AXTextArea" && value == expected + "\n") {
        if key == kAXValueAttribute, snapshot.draft != nil {
          var end = CFRange(location: expected.utf16.count, length: 0)
          if let range = AXValueCreate(.cfRange, &end) {
            AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, range)
          }
        }
        RuntimeDiagnostics.record("Insertion", "Draft insertion verified")
        return .verified
      }
    }

    RuntimeDiagnostics.record("Insertion", "The composer did not confirm insertion. Use Copy in Details.", issue: true)
    // Fail closed: do not post process-wide keyboard events or touch the user's clipboard.
    // Coordinator preserves the exact reply in Details for explicit one-click Copy.
    return .failed
  }

  /// Discord replaces emoji with images. For example, AX exposes 😭 as
  /// several lines containing ":sob:" and zero-width Slate placeholders.
  /// A changed editor is evidence of an edit, not an exact text match.
  /// Only retry the read. The original key is the sole write.
  static func checkDiscordEdit(
    expected: String, draft: String?, key: AcceptedKeyText,
    delays: [Duration] = [.milliseconds(50), .milliseconds(80), .milliseconds(120), .milliseconds(180)],
    read: () -> String?
  ) async -> InsertionResult {
    for delay in delays {
      do { try await Task.sleep(for: delay) } catch { return .failed }
      guard key.wasApplied else { continue }
      guard let value = read() else { return .failed }
      if value == expected || value == expected + "\n" { return .verified }
      if value == draft || value == (draft ?? "") + "\n" { continue }
      if value.contains(where: { !$0.isWhitespace && $0 != "\u{feff}" && $0 != "\u{200b}" }) {
        return .editorChanged
      }
    }
    return .failed
  }
}
