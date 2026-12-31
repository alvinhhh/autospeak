import AppKit
import AutospeakCore
import Carbon

/// Recheck the focused field immediately before an edit and verify its value afterward.
/// No synthetic keystrokes, clipboard changes or send actions.
@MainActor
final class TextInsertionService: TextInserting {
  private weak var tracker: AccessibilityTracker?
  private let acceptedKey: AcceptedKeyText?
  private var writing = false
  private var readbackID: UInt64 = 0

  init(tracker: AccessibilityTracker, acceptedKey: AcceptedKeyText? = nil) {
    self.acceptedKey = acceptedKey
    self.tracker = tracker
  }

  func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
    await insertAndCheck(text, into: snapshot) == .verified
  }

  func insertAndCheck(_ text: String, into snapshot: FocusedComposerSnapshot) async -> InsertionResult {
    await performEdit { write(text, into: snapshot) }
  }

  struct Readback {
    let check: @MainActor (_ current: () -> Bool) async -> InsertionResult
    let verified: @MainActor () -> Void
  }

  // Only the write is exclusive. A newly authorized edit can start while
  // Messages is still reporting the previous value. The old check must
  // neither read the new field nor move its caret.
  func performEdit(_ write: () -> Readback?) async -> InsertionResult {
    guard !Task.isCancelled, !writing else { return .failed }
    writing = true
    let readback = write()
    writing = false
    guard let readback else { return .failed }
    readbackID &+= 1
    let id = readbackID
    func current() -> Bool { readbackID == id && !Task.isCancelled }
    let result = await readback.check(current)
    guard current() else { return .failed }
    switch result {
    case .verified:
      readback.verified()
      RuntimeDiagnostics.record("Insertion", "Draft insertion verified")
    case .editorChanged:
      RuntimeDiagnostics.record("Insertion", "The editor changed after the approved edit")
    case .failed:
      RuntimeDiagnostics.record("Insertion", "The composer did not confirm insertion. Use Copy in Details.", issue: true)
    }
    return result
  }

  private func write(_ text: String, into snapshot: FocusedComposerSnapshot) -> Readback? {
    let clean = DraftCompletion.cleanInsertion(text, continuing: snapshot.draft != nil)
    guard !clean.isEmpty,
          snapshot.canSuggestInline, snapshot.hasKeyboardFocus,
          !snapshot.isSecureField,
          !snapshot.isPrivateWindow,
          !IsSecureEventInputEnabled(),
          let tracker,
          let field = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: true)
    else { return nil }

    // Direct AXValue changes can leave a web editor's document out of sync with
    // its internal model. Prefer the accepting key's original input path.
    let expected = (snapshot.draft ?? "") + clean
    let nativeAXEdit = acceptedKey == nil && snapshot.browserURL == nil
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
        guard !Task.isCancelled, !IsSecureEventInputEnabled(),
              let verified = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: true),
              CFEqual(verified, field) else { return nil }
      }
      let selection = nativeAXEdit ? nil : AccessibilityTracker.selection(field)
      if !nativeAXEdit {
        if let draft = snapshot.draft {
          guard let selection, let live = AccessibilityTracker.attr(field, "AXValue") as? String,
                let current = AccessibilityTracker.draftText(live, selection: selection, web: snapshot.axRole == "AXTextArea"),
                current.utf16.elementsEqual(draft.utf16)
          else { return nil }
        } else if let selection, selection.length != 0 {
          return nil
        }
        // Selection and value reads can block while focus moves within the
        // same process. A PID check on the keyboard thread can't catch that.
        guard Self.stillFocused(field) else { return nil }
      }
      if let acceptedKey {
        guard snapshot.axRole == "AXTextArea", key == kAXSelectedTextAttribute,
              let selection, selection.length == 0,
              acceptedKey.authorize(clean, processID: snapshot.processID) else { return nil }
      } else {
        let insertion = key == kAXSelectedTextAttribute ? clean : expected
        if nativeAXEdit {
          guard Self.canInsertNative(draft: snapshot.draft, stillFocused: { Self.stillFocused(field) }, read: {
            Self.readNativeInsertionState(field, role: snapshot.axRole)
          }, canEdit: { !Task.isCancelled && !IsSecureEventInputEnabled() }) else { return nil }
        }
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
      return Readback(check: { [acceptedKey] current in
        await Self.checkEdit(expected: expected, draft: snapshot.draft, key: acceptedKey,
                             allowNewline: snapshot.axRole == "AXTextArea",
                             read: { current() ? readFocusedValue() : nil })
      }, verified: {
        if key == kAXValueAttribute,
           let live = tracker.resolveVerifiedElement(for: snapshot, requireInlineTarget: false),
           CFEqual(live, field),
           Self.shouldAdvanceCaret(draft: snapshot.draft, expected: expected,
                                   stillFocused: { Self.stillFocused(field) },
                                   read: { Self.readNativeInsertionState(field, role: snapshot.axRole) },
                                   canEdit: { !Task.isCancelled && !IsSecureEventInputEnabled() }) {
          var end = CFRange(location: expected.utf16.count, length: 0)
          if let range = AXValueCreate(.cfRange, &end) {
            AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, range)
          }
        }
      })
    }

    RuntimeDiagnostics.record("Insertion", "The composer did not confirm insertion. Use Copy in Details.", issue: true)
    // Do not retry with process-wide keys or touch the clipboard.
    return nil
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

  struct NativeInsertionState {
    let value: String?
    let selection: CFRange?
    let characterCount: Int?

    init(value: String?, selection: CFRange?, characterCount: Int? = nil) {
      self.value = value
      self.selection = selection
      self.characterCount = characterCount
    }
  }

  /// Finish the blocking focus check before reading the value and insertion
  /// point together. No further AX query belongs between this check and the edit.
  /// AX has no conditional write: a host can still change after the batch read,
  /// and the host need not return the batch's attributes atomically.
  static func canInsertNative(
    draft: String?, stillFocused: () -> Bool, read: () -> NativeInsertionState?, canEdit: () -> Bool
  ) -> Bool {
    guard !Task.isCancelled, canEdit(), stillFocused(), !Task.isCancelled, canEdit(),
          let state = read(), let selection = state.selection, selection.length == 0
    else { return false }
    if let draft {
      guard let value = state.value, value.utf16.elementsEqual(draft.utf16),
            selection.location == draft.utf16.count,
            state.characterCount == nil || state.characterCount == draft.utf16.count
      else { return false }
    } else {
      // Match native empty-editor rules. A placeholder is never an empty value;
      // an unavailable value requires a positive zero count and a known caret.
      guard selection.location == 0,
            state.characterCount == nil || state.characterCount == 0,
            state.value == "" || (state.value == nil && state.characterCount == 0)
      else { return false }
    }
    return !Task.isCancelled && canEdit()
  }

  private static func readNativeInsertionState(_ field: AXUIElement, role: String) -> NativeInsertionState? {
    let names = ["AXValue", "AXSelectedTextRange", "AXNumberOfCharacters", "AXRole", "AXSubrole",
                 "AXMarkedTextRange", "AXFocused", "AXEnabled"]
    var result: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(field, names as CFArray, [], &result) == .success,
          let values = result as? [Any] else { return nil }
    return nativeInsertionState(values, role: role)
  }

  static func nativeInsertionState(_ values: [Any], role: String) -> NativeInsertionState? {
    guard values.count == 8, values[3] as? String == role, role == "AXTextField" || role == "AXTextArea",
          values[4] as? String != "AXSecureTextField",
          values[4] is String || unavailableNativeAttribute(values[4]),
          values[6] as? Bool == true || unavailableNativeAttribute(values[6]),
          values[7] as? Bool == true || unavailableNativeAttribute(values[7])
    else { return nil }
    if !unavailableNativeAttribute(values[5]) {
      let marked = values[5] as CFTypeRef
      var range = CFRange()
      guard CFGetTypeID(marked) == AXValueGetTypeID(),
            AXValueGetValue(marked as! AXValue, .cfRange, &range), range.length == 0 else { return nil }
    }
    let value = values[0] as? String
    let count = values[2] as? Int
    guard value != nil || unavailableNativeAttribute(values[0]),
          count != nil || unavailableNativeAttribute(values[2])
    else { return nil }
    let rawRange = values[1] as CFTypeRef
    var selection = CFRange()
    guard CFGetTypeID(rawRange) == AXValueGetTypeID(),
          AXValueGetValue(rawRange as! AXValue, .cfRange, &selection)
    else { return nil }
    return NativeInsertionState(value: value, selection: selection, characterCount: count)
  }

  private static func unavailableNativeAttribute(_ attribute: Any) -> Bool {
    let value = attribute as CFTypeRef
    if CFGetTypeID(value) == CFNullGetTypeID() { return true }
    var error = AXError.success
    guard CFGetTypeID(value) == AXValueGetTypeID(),
          AXValueGetValue(value as! AXValue, .axError, &error)
    else { return false }
    return error == .attributeUnsupported || error == .noValue
  }

  static func shouldAdvanceCaret(
    draft: String?, expected: String, stillFocused: () -> Bool,
    read: () -> NativeInsertionState?, canEdit: () -> Bool
  ) -> Bool {
    guard !Task.isCancelled, canEdit(), stillFocused(), !Task.isCancelled, canEdit(),
          let state = read(),
          state.characterCount == nil || state.characterCount == expected.utf16.count,
          shouldAdvanceCaret(draft: draft ?? "", expected: expected, read: { state.value }, selection: { state.selection })
    else { return false }
    return !Task.isCancelled && canEdit()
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
        if value.utf16.elementsEqual(expected.utf16)
          || (allowNewline && value.utf16.elementsEqual((expected + "\n").utf16)) { return .verified }
        if let draft, value.utf16.elementsEqual(draft.utf16) { continue }
        if value.utf16.elementsEqual(((draft ?? "") + "\n").utf16) { continue }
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
