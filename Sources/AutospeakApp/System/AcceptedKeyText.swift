import AutospeakCore
import CoreGraphics
import Foundation
import os

/// One accepting key can carry text through the host's normal editor. Never queue a
/// second event. Only this key waits for the live conversation and caret checks.
/// The event itself stays on the keyboard thread.
final class AcceptedKeyText: Sendable {
  let processID: Int32
  private let layout: ShortcutLayout
  private let deadline: DispatchTime
  private let ready = DispatchSemaphore(value: 0)
  private enum State: Sendable { case waiting, verified(String), applying, finished, applied }
  private let state = OSAllocatedUnfairLock<State>(initialState: .waiting)

  init(processID: Int32, layout: ShortcutLayout = .us, budget: DispatchTimeInterval = .milliseconds(230)) {
    self.processID = processID
    self.layout = layout
    deadline = .now() + budget
  }

  private static func canInsert(_ text: String) -> Bool {
    !text.isEmpty && text.utf16.count <= ReplySuggestion.maximumInsertionUTF16Count
      && DraftCompletion.cleanInsertion(text, continuing: true) == text
  }

  func authorize(_ text: String, processID pid: Int32) -> Bool {
    guard pid > 0, pid == processID, Self.canInsert(text) else { return false }
    let accepted = state.withLock { state in
      guard case .waiting = state, DispatchTime.now() < deadline else { return false }
      state = .verified(text)
      return true
    }
    if accepted { ready.signal() }
    return accepted
  }

  func cancel() {
    state.withLock { state in
      if case .applied = state { return }
      state = .finished
    }
    ready.signal()
  }

  /// Authorization alone doesn't mean the callback was able to return the edit.
  var wasApplied: Bool {
    state.withLock { if case .applied = $0 { return true }; return false }
  }

  var wasRejected: Bool {
    state.withLock { if case .finished = $0 { return true }; return false }
  }

  func applyIfApproved(to event: CGEvent, stillCurrent: () -> Bool) -> Bool {
    withApprovedEdit(to: event) { apply in stillCurrent() && apply() }
  }

  // Wait without holding the tap lock. The callback then checks focus, rewrites
  // the event and records the matching release under one lock.
  func withApprovedEdit(to event: CGEvent, _ perform: (_ apply: () -> Bool) -> Bool) -> Bool {
    guard let text = waitForText() else { return false }
    let applied = perform {
      state.withLockUnchecked { state in
        guard case .applying = state, DispatchTime.now() < deadline,
              Self.apply(text, to: event, layout: layout) else { return false }
        state = .applied
        return true
      }
    }
    if !applied { cancel() }
    return applied
  }

  /// The callback holds no other locks while the user-initiated edit is being checked.
  func waitForText() -> String? {
    guard state.withLock({ state in
      switch state {
      case .applying, .finished, .applied: return false
      case .waiting, .verified: return true
      }
    }) else { return nil }
    let result = ready.wait(timeout: deadline)
    return state.withLock { state in
      // A second waiter can time out after the first has claimed the edit.
      // It must never invalidate an in-flight edit or erase its receipt.
      switch state {
      case .applying, .finished, .applied: return nil
      case .waiting, .verified: break
      }
      guard result == .success, DispatchTime.now() < deadline, case .verified(let value) = state else {
        state = .finished
        return nil
      }
      state = .applying
      return value
    }
  }

  static func apply(_ text: String, to event: CGEvent, layout: ShortcutLayout = .us) -> Bool {
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    let modifiers = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn])
    let shiftedDigit = modifiers == .maskShift && layout.shiftedDigit(code) != nil
    guard canInsert(text), event.type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
          shiftedDigit || (modifiers.isEmpty && (code == 48 || layout[code].number != nil))
    else { return false }
    let units = Array(text.utf16)
    // Change the accepting key to a printable key. The editor receives one text
    // edit, so Backspace, undo and its normal input listeners work as for typing.
    if shiftedDigit { event.flags.remove(.maskShift) }
    event.setIntegerValueField(.keyboardEventKeycode, value: 0)
    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
    var received = [UniChar](repeating: 0, count: units.count + 1)
    var count = 0
    event.keyboardGetUnicodeString(maxStringLength: received.count, actualStringLength: &count, unicodeString: &received)
    return count == units.count && received.prefix(count).elementsEqual(units)
  }
}
