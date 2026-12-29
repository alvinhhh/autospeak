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
    await insertAndCheck(text, into: snapshot) == .verified
  }

  func insertAndCheck(_ text: String, into snapshot: FocusedComposerSnapshot) async -> InsertionResult {
    guard !Task.isCancelled, !isInserting else { return .failed }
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
      if strategies.count > 1 {
        if key == strategies.first {
          var writable = DarwinBoolean(false)
          if AXUIElementIsAttributeSettable(field, key as CFString, &writable) == .success && !writable.boolValue {
            continue
          }
        }
        // AX calls can take long enough for focus to move. Verify the field
        // after the query, before reading its contents and writing.
        guard !IsSecureEventInputEnabled(),
              let verified = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: true),
              CFEqual(verified, field) else { return .failed }
      }
      let selection = AccessibilityTracker.selection(field)
      if let draft = snapshot.draft {
        guard let selection, let live = AccessibilityTracker.attr(field, "AXValue") as? String,
              let current = AccessibilityTracker.draftText(live, selection: selection, web: snapshot.axRole == "AXTextArea"),
              current.utf16.elementsEqual(draft.utf16)
        else { return .failed }
      } else if let selection, selection.length != 0 {
        return .failed
      }
      // Selection and value reads can block while focus moves within the
      // same process. A PID check on the keyboard thread can't catch that.
      guard Self.stillFocused(field) else { return .failed }
      if let acceptedKey {
        guard snapshot.axRole == "AXTextArea", key == kAXSelectedTextAttribute,
              let selection, selection.length == 0,
              acceptedKey.authorize(clean, processID: snapshot.processID) else { return .failed }
      } else {
        let insertion = key == kAXSelectedTextAttribute ? clean : expected
        let status = AXUIElementSetAttributeValue(field, key as CFString, insertion as CFString)
        // A timed-out write can still reach the editor. Only an explicit
        // rejection of the attribute permits trying the other strategy.
        if Self.allowsFallback(after: status) { continue }
        guard status == .success || status == .cannotComplete else { break }
      }
      func readFocusedValue() -> String? {
        guard let live = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: false),
              CFEqual(live, field) else { return nil }
        let value = AccessibilityTracker.attr(live, "AXValue") as? String ?? ""
        return Self.stillFocused(field) ? value : nil
      }
      let result = await Self.checkEdit(expected: expected, draft: snapshot.draft, key: acceptedKey,
                                        allowNewline: snapshot.axRole == "AXTextArea", read: readFocusedValue)
      switch result {
      case .verified:
        if key == kAXValueAttribute, let draft = snapshot.draft,
           Self.shouldAdvanceCaret(draft: draft, expected: expected, read: readFocusedValue,
                                   selection: { AccessibilityTracker.selection(field) }),
           Self.stillFocused(field) {
          var end = CFRange(location: expected.utf16.count, length: 0)
          if let range = AXValueCreate(.cfRange, &end) {
            AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, range)
          }
        }
        RuntimeDiagnostics.record("Insertion", "Draft insertion verified")
      case .editorChanged:
        RuntimeDiagnostics.record("Insertion", "The editor changed after the approved edit")
      case .failed:
        RuntimeDiagnostics.record("Insertion", "The composer did not confirm insertion. Use Copy in Details.", issue: true)
      }
      return result
    }

    RuntimeDiagnostics.record("Insertion", "The composer did not confirm insertion. Use Copy in Details.", issue: true)
    // Fail closed: do not post process-wide keyboard events or touch the user's clipboard.
    // Coordinator preserves the exact reply in Details for explicit one-click Copy.
    return .failed
  }

  static func allowsFallback(after status: AXError) -> Bool {
    status == .attributeUnsupported || status == .notImplemented || status == .illegalArgument
  }

  private static func stillFocused(_ field: AXUIElement) -> Bool {
    guard !Task.isCancelled, !IsSecureEventInputEnabled(),
          let focused = AccessibilityTracker.element(
            AccessibilityTracker.attr(AXUIElementCreateSystemWide(), "AXFocusedUIElement"))
    else { return false }
    return CFEqual(focused, field) && !Task.isCancelled && !IsSecureEventInputEnabled()
  }

  /// AXValue can leave the insertion point at the old end. Readback awaited
  /// the host, so recheck the target and the exact UTF-16 offsets before moving it.
  static func shouldAdvanceCaret(
    draft: String, expected: String, read: () -> String?, selection: () -> CFRange?
  ) -> Bool {
    guard !Task.isCancelled, let value = read(), value.utf16.elementsEqual(expected.utf16),
          let after = selection(), after.length == 0, after.location == draft.utf16.count
    else { return false }
    return !Task.isCancelled
  }

  /// Rich editors can represent emoji with image labels and zero-width
  /// placeholders. Keep a changed value distinct from an exact match. Retry
  /// only the read, and stop immediately if the verified element goes away.
  static func checkEdit(
    expected: String, draft: String?, key: AcceptedKeyText?, allowNewline: Bool = true,
    delays: [Duration]? = nil,
    read: () -> String?
  ) async -> InsertionResult {
    // Discord may still expose an empty line or the original draft while
    // replacing emoji. Give applied keys one more read without resending.
    var schedule: [Duration] = delays ?? [.milliseconds(30), .milliseconds(60), .milliseconds(120), .milliseconds(220)]
    if delays == nil, key != nil { schedule.append(.milliseconds(350)) }
    return await withTaskCancellationHandler {
      for delay in schedule {
        do { try await Task.sleep(for: delay) } catch { return .failed }
        if key?.wasRejected == true { return .failed }
        guard key?.wasApplied != false else { continue }
        guard !Task.isCancelled, let value = read(), !Task.isCancelled else { return .failed }
        if value == expected || (allowNewline && value == expected + "\n") { return .verified }
        if value == draft || value == (draft ?? "") + "\n" { continue }
        if value.contains(where: { !$0.isWhitespace && $0 != "\u{feff}" && $0 != "\u{200b}" }) {
          return .editorChanged
        }
      }
      return .failed
    } onCancel: {
      key?.cancel()
    }
  }
}
