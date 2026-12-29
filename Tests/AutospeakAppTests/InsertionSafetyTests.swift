import AutospeakCore
import CoreGraphics
import XCTest
@testable import AutospeakApp

final class InsertionSafetyTests: XCTestCase {
  @MainActor func testDelayedEmojiReplacementAfterContinuingADraftDoesNotRetryTheKey() async throws {
    let draft = "I saw it"
    let suffix = " 😭"
    let gate = AcceptedKeyText(processID: 42, budget: .seconds(2))
    // Local event only. Nothing is posted to an application.
    let tab = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
    tab.flags = []
    XCTAssertTrue(gate.authorize(suffix, processID: 42))
    XCTAssertTrue(gate.applyIfApproved(to: tab) { true })
    var reads = 0
    let result = await TextInsertionService.checkEdit(expected: draft + suffix, draft: draft, key: gate) {
      reads += 1
      switch reads {
      case 1: return draft
      case 2: return draft + "\n"
      case 3: return "\u{feff}\n"
      case 4: return ""
      default: return draft + " \n\n:sob:\n\u{feff}\n"
      }
    }
    XCTAssertEqual(result, .editorChanged)
    XCTAssertEqual(reads, 5)
    XCTAssertFalse(gate.authorize(suffix, processID: 42))
    XCTAssertFalse(gate.applyIfApproved(to: tab) { XCTFail("Already consumed"); return true })
    XCTAssertTrue(gate.wasApplied)
  }

  @MainActor func testCancellationRevokesPendingKeyBeforeCallbackCanUseIt() async {
    let gate = AcceptedKeyText(processID: 42, budget: .seconds(2))
    XCTAssertTrue(gate.authorize("hello", processID: 42))
    let task = Task { @MainActor in
      withUnsafeCurrentTask { $0?.cancel() }
      return await TextInsertionService.checkEdit(expected: "hello", draft: nil, key: gate, delays: [.zero]) {
        XCTFail("Cancelled edit must not read the editor")
        return "hello"
      }
    }
    let result = await task.value
    XCTAssertEqual(result, .failed)
    XCTAssertNil(gate.waitForText())
    XCTAssertFalse(gate.wasApplied)
  }

  @MainActor func testCancellationDuringReadCannotConfirmTheOldDraft() async {
    let task = Task { @MainActor in
      await TextInsertionService.checkEdit(expected: "hello there", draft: "hello", key: nil, delays: [.zero]) {
        withUnsafeCurrentTask { $0?.cancel() }
        return "hello there"
      }
    }
    let result = await task.value
    XCTAssertEqual(result, .failed)
  }

  @MainActor func testCaretRepairRequiresTheSameTargetValueAndUnmovedUTF16Caret() {
    let draft = "👋 café"
    let expected = draft + " tomorrow"
    let oldEnd = draft.utf16.count
    func shouldMove(_ value: String?, _ location: Int, length: Int = 0) -> Bool {
      TextInsertionService.shouldAdvanceCaret(draft: draft, expected: expected, read: { value }) {
        CFRange(location: location, length: length)
      }
    }
    XCTAssertTrue(shouldMove(expected, oldEnd))
    XCTAssertFalse(shouldMove(nil, oldEnd))
    XCTAssertFalse(shouldMove(expected + "!", oldEnd))
    XCTAssertFalse(shouldMove("👋 cafe\u{301} tomorrow", oldEnd))
    XCTAssertFalse(shouldMove(expected, draft.count))
    XCTAssertFalse(shouldMove(expected, oldEnd, length: 1))
    XCTAssertFalse(shouldMove(expected, expected.utf16.count))
  }
}
