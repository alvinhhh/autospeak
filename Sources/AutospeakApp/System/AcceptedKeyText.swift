import AutospeakCore
import CoreGraphics
import Foundation
import os

/// One accepting key can carry text through the host's normal editor. Never queue a
/// second event. Only this key waits for the live conversation and caret checks.
/// The event itself stays on the keyboard thread.
final class AcceptedKeyText: Sendable {
  let processID: Int32
  private let deadline: DispatchTime
  private let ready = DispatchSemaphore(value: 0)
  private enum State: Sendable { case waiting, verified(String), finished }
  private let state = OSAllocatedUnfairLock<State>(initialState: .waiting)

  init(processID: Int32, budget: DispatchTimeInterval = .milliseconds(230)) {
    self.processID = processID
    deadline = .now() + budget
  }

  private static func canInsert(_ text: String) -> Bool {
    !text.isEmpty && text.utf16.count <= 1024 && DraftCompletion.cleanInsertion(text, continuing: true) == text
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
    state.withLock { $0 = .finished }
    ready.signal()
  }

  /// The callback holds no other locks while the user-initiated edit is being checked.
  func waitForText() -> String? {
    guard state.withLock({ if case .finished = $0 { return false }; return true }) else { return nil }
    let result = ready.wait(timeout: deadline)
    return state.withLock { state in
      defer { state = .finished }
      guard result == .success, DispatchTime.now() < deadline, case .verified(let value) = state else { return nil }
      return value
    }
  }

  static func apply(_ text: String, to event: CGEvent) -> Bool {
    guard canInsert(text), event.type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
          [48, 18, 19, 20, 21, 23].contains(event.getIntegerValueField(.keyboardEventKeycode)),
          event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    else { return false }
    let units = Array(text.utf16)
    // Change the accepting key to a printable key. The editor receives one text
    // edit, so Backspace, undo and its normal input listeners work as for typing.
    event.setIntegerValueField(.keyboardEventKeycode, value: 0)
    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
    var received = [UniChar](repeating: 0, count: units.count + 1)
    var count = 0
    event.keyboardGetUnicodeString(maxStringLength: received.count, actualStringLength: &count, unicodeString: &received)
    return count == units.count && received.prefix(count).elementsEqual(units)
  }
}
