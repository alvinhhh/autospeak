import AutospeakCore
import ApplicationServices
import CoreGraphics
import XCTest
@testable import AutospeakApp

final class InsertionSafetyTests: XCTestCase {
  @MainActor func testSharedInserterAcceptsAnotherEditBeforeOldReadbackFinishes() async throws {
    let tracker = AccessibilityTracker()
    let service = TextInsertionService(tracker: tracker)
    for finishOldFirst in [true, false] {
      var writes: [Int] = [], reads: [Int] = [], caretRepairs: [Int] = []
      let started = [XCTestExpectation(description: "First write"), XCTestExpectation(description: "Next write")]
      var pending: [Int: CheckedContinuation<Void, Never>] = [:]
      func edit(_ number: Int) -> Task<InsertionResult, Never> {
        Task {
          await service.performEdit {
            writes.append(number)
            // Both fields would verify with the same value and caret.
            return .init(check: { current in
              await withCheckedContinuation {
                pending[number] = $0
                started[number].fulfill()
              }
              if current() { reads.append(number) }
              return .verified
            }, verified: { caretRepairs.append(number) })
          }
        }
      }
      defer { for continuation in pending.values { continuation.resume() } }
      let old = edit(0)
      guard await XCTWaiter.fulfillment(of: [started[0]], timeout: 2) == .completed else {
        return XCTFail("The first edit did not reach readback")
      }
      let fresh = edit(1)
      guard await XCTWaiter.fulfillment(of: [started[1]], timeout: 2) == .completed else {
        return XCTFail("An old readback blocked the new edit")
      }
      for number in (finishOldFirst ? [0, 1] : [1, 0]) {
        try XCTUnwrap(pending.removeValue(forKey: number)).resume()
        let result = await (number == 0 ? old : fresh).value
        XCTAssertEqual(result, number == 0 ? .failed : .verified)
      }
      XCTAssertEqual(writes, [0, 1])
      XCTAssertEqual(reads, [1])
      XCTAssertEqual(caretRepairs, [1])
    }
  }

  @MainActor func testNativeBatchRejectsCompositionOrLostFocusBeforeEdit() throws {
    var range = CFRange(location: 4, length: 0)
    let caret = try XCTUnwrap(AXValueCreate(.cfRange, &range))
    range = CFRange(location: 0, length: 4)
    let marked = try XCTUnwrap(AXValueCreate(.cfRange, &range))
    var unsupported = AXError.attributeUnsupported
    let missing = try XCTUnwrap(AXValueCreate(.axError, &unsupported))
    var error = AXError.cannotComplete
    let failed = try XCTUnwrap(AXValueCreate(.axError, &error))
    let role = "AXTextField"
    let original: [Any] = ["café", caret, 4, role, missing, missing, true, true]
    let state = try XCTUnwrap(TextInsertionService.nativeInsertionState(original, role: role))
    XCTAssertEqual(state.value, "café")
    XCTAssertEqual(state.selection?.location, 4)
    XCTAssertEqual(state.characterCount, 4)
    for (index, value): (Int, Any) in [(0, failed), (1, missing), (2, failed), (3, "AXButton"),
                                          (4, "AXSecureTextField"), (5, marked), (5, failed), (6, false), (7, false)] {
      var changed = original
      changed[index] = value
      XCTAssertNil(TextInsertionService.nativeInsertionState(changed, role: role), "attribute \(index)")
    }
    XCTAssertNil(TextInsertionService.nativeInsertionState([], role: role))
    XCTAssertNotNil(TextInsertionService.nativeInsertionState(["café", caret, NSNull(), role, NSNull(),
                                                               caret, missing, missing], role: role))
  }

  @MainActor func testNativeInsertionRejectsSelectionMovedDuringFinalFocusRead() {
    let draft = "hello"
    for changed in [CFRange(location: 0, length: 0), CFRange(location: 3, length: 2)] {
      var state = TextInsertionService.NativeInsertionState(
        value: draft, selection: CFRange(location: draft.utf16.count, length: 0))
      XCTAssertFalse(TextInsertionService.canInsertNative(draft: draft, stillFocused: {
        state = .init(value: draft, selection: changed)
        return true
      }, read: { state }, canEdit: { true }))
    }
  }

  @MainActor func testNativeInsertionRejectsContentChangedDuringFinalFocusRead() {
    let draft = "hello"
    // Even unchanged length and caret cannot authorize a different value.
    var state = TextInsertionService.NativeInsertionState(
      value: draft, selection: CFRange(location: draft.utf16.count, length: 0))
    XCTAssertFalse(TextInsertionService.canInsertNative(draft: draft, stillFocused: {
      state = .init(value: "world", selection: CFRange(location: draft.utf16.count, length: 0))
      return true
    }, read: { state }, canEdit: { true }))
  }

  @MainActor func testNativeInsertionRejectsTypingInInitiallyEmptyFieldDuringFinalFocusRead() {
    for changedSelection in [CFRange(location: 0, length: 0), CFRange(location: 1, length: 0)] {
      var state = TextInsertionService.NativeInsertionState(
        value: "", selection: CFRange(location: 0, length: 0), characterCount: 0)
      XCTAssertFalse(TextInsertionService.canInsertNative(draft: nil, stillFocused: {
        state = .init(value: "x", selection: changedSelection, characterCount: 1)
        return true
      }, read: { state }, canEdit: { true }))
    }
  }

  @MainActor func testNativeEmptyInsertionRequiresPositiveEmptyValueAndAnInsertionPoint() {
    func allowed(_ value: String?, _ selection: CFRange?, count: Int? = nil) -> Bool {
      TextInsertionService.canInsertNative(draft: nil, stillFocused: { true }, read: {
        .init(value: value, selection: selection, characterCount: count)
      }, canEdit: { true })
    }
    let start = CFRange(location: 0, length: 0)
    XCTAssertTrue(allowed("", start))
    XCTAssertTrue(allowed("", start, count: 0))
    XCTAssertTrue(allowed(nil, start, count: 0))
    XCTAssertFalse(allowed(nil, start))
    XCTAssertFalse(allowed("", nil, count: 0))
    XCTAssertFalse(allowed(nil, nil, count: 0))
    XCTAssertFalse(allowed("", CFRange(location: 1, length: 0), count: 0))
    XCTAssertFalse(allowed("", CFRange(location: 0, length: 1), count: 0))
    XCTAssertFalse(allowed("", start, count: 1))
    XCTAssertFalse(allowed("", start, count: -1))
    // Placeholder labels and web-only structural whitespace are not native emptiness.
    for value in ["iMessage", "Text Message", " ", "\n", "\u{feff}\n", "draft"] {
      XCTAssertFalse(allowed(value, start, count: 0))
    }
  }

  @MainActor func testNativeDraftInsertionRequiresExactUTF16ValueAndEndCaret() {
    let draft = "👋 café"
    func allowed(_ value: String?, _ selection: CFRange?) -> Bool {
      TextInsertionService.canInsertNative(draft: draft, stillFocused: { true }, read: {
        .init(value: value, selection: selection)
      }, canEdit: { true })
    }
    let end = CFRange(location: draft.utf16.count, length: 0)
    XCTAssertTrue(allowed(draft, end))
    XCTAssertFalse(allowed(nil, end))
    XCTAssertFalse(allowed(draft, nil))
    XCTAssertFalse(allowed("👋 cafe\u{301}", end))
    XCTAssertFalse(allowed(draft + "\n", end))
    XCTAssertFalse(allowed(draft, CFRange(location: draft.count, length: 0)))
  }

  @MainActor func testNativeInsertionDoesNotReadAfterFocusLossOrAuthorizeFailedRead() {
    XCTAssertFalse(TextInsertionService.canInsertNative(draft: nil, stillFocused: { false }, read: {
      XCTFail("A field without focus must not be read for insertion")
      return nil
    }, canEdit: { true }))
    XCTAssertFalse(TextInsertionService.canInsertNative(
      draft: nil, stillFocused: { true }, read: { nil }, canEdit: { true }))
  }

  @MainActor func testNativeInsertionRechecksSafetyAfterBlockingFocusAndStateReads() {
    var safe = true
    XCTAssertFalse(TextInsertionService.canInsertNative(draft: nil, stillFocused: {
      safe = false
      return true
    }, read: {
      XCTFail("A cancelled or secure field must not be read for insertion")
      return nil
    }, canEdit: { safe }))

    safe = true
    XCTAssertFalse(TextInsertionService.canInsertNative(draft: nil, stillFocused: { true }, read: {
      safe = false
      return .init(value: "", selection: CFRange(location: 0, length: 0), characterCount: 0)
    }, canEdit: { safe }))
  }

  @MainActor func testNativeInsertionRejectsCancellationDuringStateRead() async {
    let task = Task { @MainActor in
      TextInsertionService.canInsertNative(draft: nil, stillFocused: { true }, read: {
        withUnsafeCurrentTask { $0?.cancel() }
        return .init(value: "", selection: CFRange(location: 0, length: 0), characterCount: 0)
      }, canEdit: { !Task.isCancelled })
    }
    let allowed = await task.value
    XCTAssertFalse(allowed)
  }

  @MainActor func testUnchangedNativeDraftAndEmptyFieldCanBeVerified() async {
    let drafts: [String?] = [nil, "👋 café"]
    for draft in drafts {
      var focusReads = 0
      let value = draft ?? ""
      let allowed = TextInsertionService.canInsertNative(draft: draft, stillFocused: {
        focusReads += 1
        return true
      }, read: {
        .init(value: value, selection: CFRange(location: value.utf16.count, length: 0),
              characterCount: value.utf16.count)
      }, canEdit: { true })
      XCTAssertTrue(allowed)
      XCTAssertEqual(focusReads, 1)
      let expected = value + " tomorrow"
      let result = await TextInsertionService.checkEdit(
        expected: expected, draft: draft, key: nil, allowNewline: false, delays: [.zero], read: { expected })
      XCTAssertEqual(result, .verified)
    }
  }

  @MainActor func testCaretRepairRejectsChangesDuringItsFinalFocusRead() {
    for draft: String? in [nil, "hello"] {
      let expected = (draft ?? "") + " there"
      let oldEnd = CFRange(location: (draft ?? "").utf16.count, length: 0)
      let original = TextInsertionService.NativeInsertionState(value: expected, selection: oldEnd)
      let changes: [TextInsertionService.NativeInsertionState] = [
        .init(value: expected + "!", selection: oldEnd),
        .init(value: expected, selection: CFRange(location: draft == nil ? 1 : 0, length: 0)),
        .init(value: expected, selection: CFRange(location: 0, length: 2)),
        .init(value: expected, selection: CFRange(location: expected.utf16.count, length: 0)),
        .init(value: expected, selection: nil)
      ]
      for changed in changes {
        var state = original
        XCTAssertFalse(TextInsertionService.shouldAdvanceCaret(
          draft: draft, expected: expected, stillFocused: {
            state = changed
            return true
          }, read: { state }, canEdit: { true }))
      }
      XCTAssertTrue(TextInsertionService.shouldAdvanceCaret(
        draft: draft, expected: expected, stillFocused: { true }, read: { original }, canEdit: { true }))
    }
  }

  @MainActor func testReadbackRequiresExactUTF16ForExpectedAndUnchangedDraftValues() async {
    let expected = "café 👩‍💻"
    let normalized = "cafe\u{301} 👩‍💻"
    XCTAssertEqual(expected, normalized)
    XCTAssertFalse(expected.utf16.elementsEqual(normalized.utf16))
    for allowNewline in [false, true] {
      let suffix = allowNewline ? "\n" : ""
      let exact = await TextInsertionService.checkEdit(
        expected: expected, draft: nil, key: nil, allowNewline: allowNewline,
        delays: [.zero], read: { expected + suffix })
      XCTAssertEqual(exact, .verified)
      let changed = await TextInsertionService.checkEdit(
        expected: expected, draft: nil, key: nil, allowNewline: allowNewline,
        delays: [.zero], read: { normalized + suffix })
      XCTAssertEqual(changed, .editorChanged)
      let changedDraft = await TextInsertionService.checkEdit(
        expected: expected + " tomorrow", draft: expected, key: nil, allowNewline: allowNewline,
        delays: [.zero], read: { normalized + suffix })
      XCTAssertEqual(changedDraft, .editorChanged)
    }
  }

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
