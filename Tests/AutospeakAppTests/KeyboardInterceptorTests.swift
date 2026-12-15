import CoreGraphics
import XCTest
import AutospeakCore
@testable import AutospeakApp

final class KeyboardInterceptorTests: XCTestCase {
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
