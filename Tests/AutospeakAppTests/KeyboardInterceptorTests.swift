import CoreGraphics
import XCTest
import AutospeakCore
@testable import AutospeakApp

final class KeyboardInterceptorTests: XCTestCase {
  func testEditorTextRequiresSingleUseApprovalForTheRightProcess() {
    let gate = AcceptedKeyText(processID: 50)
    XCTAssertFalse(gate.authorize("hello", processID: 8))
    for badInput in ["", " ", "\n", "abc\rxyz", "a\tb", "x\u{202e}y", String(repeating: "x", count: 1025)] {
      XCTAssertFalse(gate.authorize(badInput, processID: 50))
    }
    XCTAssertTrue(gate.authorize(" on Friday 👩‍💻", processID: 50))
    XCTAssertFalse(gate.authorize("another", processID: 50))
    XCTAssertEqual(gate.waitForText(), " on Friday 👩‍💻")
    XCTAssertNil(gate.waitForText())
    XCTAssertFalse(gate.authorize("too late", processID: 50))
    let expired = AcceptedKeyText(processID: 12, budget: .milliseconds(0))
    XCTAssertNil(expired.waitForText())
    XCTAssertFalse(expired.authorize("late edit", processID: 12))
    let cancelled = AcceptedKeyText(processID: 42)
    XCTAssertTrue(cancelled.authorize("correct", processID: 42))
    cancelled.cancel()
    XCTAssertNil(cancelled.waitForText())
  }

  func testAcceptingEventPreservesTheExactTextIncludingEmojiAndBoundarySpaces() throws {
    for value in ["test", " ok", "here 👩‍💻", " mañana!", "日本語", String(repeating: "a", count: 140)] {
      let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
      key.flags = []
      XCTAssertTrue(AcceptedKeyText.apply(value, to: key))
      XCTAssertEqual(key.getIntegerValueField(.keyboardEventKeycode), 0)
      let roundTrip = try XCTUnwrap(CGEvent(withDataAllocator: nil, data: try XCTUnwrap(key.data)))
      var units = [UniChar](repeating: 0, count: 2048)
      var length = 0
      roundTrip.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
      XCTAssertEqual(Array(units.prefix(length)), Array(value.utf16))
      XCTAssertFalse(AcceptedKeyText.apply("duplicate", to: key))
    }
  }

  func testOnlyUnmodifiedAcceptanceKeysCanCarryAnEdit() throws {
    for code: CGKeyCode in [51, 117, 36, 76, 53, 2, 15, 0, 49] {
      let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
      key.flags = []
      XCTAssertFalse(AcceptedKeyText.apply("test", to: key))
      XCTAssertEqual(key.getIntegerValueField(.keyboardEventKeycode), Int64(code))
    }
    let tab = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
    tab.flags = .maskCommand
    XCTAssertFalse(AcceptedKeyText.apply("test", to: tab))
    tab.flags = []
    XCTAssertFalse(AcceptedKeyText.apply("a\nb", to: tab))
    tab.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
    XCTAssertFalse(AcceptedKeyText.apply("test", to: tab))
    XCTAssertEqual(tab.getIntegerValueField(.keyboardEventKeycode), 48)
  }

  @MainActor func testTapCallbackCanRunOffMainThreadAndPassThroughAnUnboundKey() async {
    let passed = await Task.detached {
      guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 51, keyDown: true),
            let proxy = OpaquePointer(bitPattern: 1) else { return false }
      let callback: CGEventTapCallBack = handleKeyboardEvent
      return callback(proxy, .keyDown, event, nil)?.takeUnretainedValue() === event
    }.value
    XCTAssertTrue(passed)
  }

  func testBackspaceAndForwardDeleteAlwaysGoToTheHost() throws {
    for keyCode: CGKeyCode in [51, 117] {
      for modifier: CGEventFlags in [[], .maskShift, .maskAlternate, .maskCommand, .maskControl] {
        let delete = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
        delete.flags = modifier
        let key = keyboardAction(for: delete, type: .keyDown)
        XCTAssertEqual(key, .otherPrintableOrEditingKey)
        var state = KeyboardStateMachine()
        state.isAllowedContext = true
        state.canInsertInline = true
        state.isGhostVisible = true
        state.suggestions = ["hello"]
        XCTAssertEqual(state.handle(key), .dismissGhostAndPassThrough)
        XCTAssertEqual(state.handle(key), .passThrough)
      }
    }
  }
}
