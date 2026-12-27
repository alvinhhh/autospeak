import CoreGraphics
import Carbon
import XCTest
import AutospeakCore
@testable import AutospeakApp

@MainActor private final class TestComposer: WindowContextCapturing, TextInserting {
  var accepted: AcceptedKeyText?
  var inserts: [String] = []
  var message = "What did you think of the show?"

  func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
    .init(transcript: "", page: .init(messages: [.init(message, author: .other)]))
  }

  func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
    if let accepted {
      guard accepted.authorize(text, processID: snapshot.processID) else { return false }
      // The web editor confirms the mutation only after the original key returns.
      try? await Task.sleep(for: .milliseconds(30))
    }
    inserts.append(text)
    return true
  }
}

final class KeyboardInterceptorTests: XCTestCase {
  @MainActor func testHoldingShortcutDoesNotRepeatRefreshOrChangeTheSelectedReply() async throws {
    try XCTSkipIf(IsSecureEventInputEnabled(), "Secure input blocks keyboard handling.")
    let field = FocusedComposerSnapshot(
      bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Chat",
      windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
      inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
      axRole: "AXTextArea", isSecureField: false, isEmpty: true,
      placeholderValue: "iMessage", processID: 47)
    let editor = TestComposer()
    let c = AutospeakCoordinator(backend: MockSuggestionBackend(), capturer: editor, inserter: editor)
    await c.handleFocusUpdate(field)
    await c.handleKeyEvent(.keyR(modifiers: .option))
    let token = try XCTUnwrap(c.activeDisplayedToken)
    var deliveries = [InterceptedKeyDelivery]()
    let state = TapState { deliveries.append($0) }
    let proxy = try XCTUnwrap(OpaquePointer(bitPattern: 1))
    func press(_ code: CGKeyCode, flags: CGEventFlags, repeated: Bool, pid: Int64 = 47) throws -> Bool {
      let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
      event.flags = flags
      event.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
      event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
      return handleKeyboardEvent(proxy, .keyDown, event, Unmanaged.passUnretained(state).toOpaque()) == nil
    }
    state.update(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
                 activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    for code: CGKeyCode in [2, 15, 48] {
      XCTAssertFalse(try press(code, flags: .maskAlternate, repeated: true, pid: 48))
      XCTAssertTrue(try press(code, flags: .maskAlternate, repeated: true))
    }
    XCTAssertTrue(try press(48, flags: [], repeated: true))
    XCTAssertTrue(try press(48, flags: [], repeated: false))
    try await Task.sleep(for: .milliseconds(25))
    XCTAssertEqual(deliveries.map(\.event), [.tab(modifiers: [])])
    XCTAssertEqual(deliveries.first?.expectedToken, token)
    XCTAssertTrue(editor.inserts.isEmpty)
  }
  @MainActor func testReturnObservesOnlyTheActiveDraftAndAlwaysPassesThrough() async throws {
    try XCTSkipIf(IsSecureEventInputEnabled(), "Secure input blocks keyboard handling.")
    let field = FocusedComposerSnapshot(
      bundleIdentifier: "com.hnc.Discord", appName: "Discord", windowTitle: "Chat",
      windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
      inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
      caretFrameAX: nil, axRole: "AXTextArea", isSecureField: false, isEmpty: false,
      placeholderValue: "Message", processID: 47)
    let editor = TestComposer()
    let c = AutospeakCoordinator(backend: MockSuggestionBackend(), capturer: editor, inserter: editor)
    await c.handleFocusUpdate(field)
    let origin = try XCTUnwrap(c.draftOrigin)
    let keys = XCTestExpectation(description: "Return and keypad Enter reached the coordinator")
    keys.expectedFulfillmentCount = 2
    keys.assertForOverFulfill = true
    var origins: [AutospeakCoordinator.SendOrigin?] = []
    let state = TapState { delivery in
      XCTAssertEqual(delivery.event, .returnOrEnter)
      origins.append(delivery.sendOrigin)
      keys.fulfill()
    }
    state.update(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                 activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    let proxy = try XCTUnwrap(OpaquePointer(bitPattern: 1))
    for (code, flags, pid) in [(CGKeyCode(36), CGEventFlags.maskShift, Int64(47)), (36, [], 48),
                               (36, [], 47), (76, [], 47)] {
      let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
      event.flags = flags
      event.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
      let result = handleKeyboardEvent(proxy, .keyDown, event, Unmanaged.passUnretained(state).toOpaque())
      XCTAssertTrue(result?.takeUnretainedValue() === event)
      XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), Int64(code))
      XCTAssertEqual(event.flags, flags)
    }
    let result = await XCTWaiter.fulfillment(of: [keys], timeout: 1)
    XCTAssertEqual(result, .completed)
    XCTAssertEqual(origins, [origin, origin])
    XCTAssertTrue(editor.inserts.isEmpty)
  }

  // Drive the same callback used by the session tap without installing a tap or
  // posting an event. A key sent directly to a process can bypass the session tap.
  private nonisolated static func tab(_ state: TapState, target: Int64) async -> (code: Int64, text: String)? {
    await Task.detached {
      guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true),
            let proxy = OpaquePointer(bitPattern: 1) else { return nil }
      event.flags = []
      event.setIntegerValueField(.eventTargetUnixProcessID, value: target)
      let result = withExtendedLifetime(state) {
        handleKeyboardEvent(proxy, .keyDown, event, Unmanaged.passUnretained(state).toOpaque())
      }
      guard let result else { return nil }
      let delivered = result.takeUnretainedValue()
      var chars = [UniChar](repeating: 0, count: 512)
      var length = 0
      delivered.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
      return (delivered.getIntegerValueField(.keyboardEventKeycode), String(decoding: chars.prefix(length), as: UTF16.self))
    }.value
  }

  @MainActor func testScreenshotSelectionPassesThroughAndKeepsOnlyTheVerifiedReply() async throws {
    try XCTSkipIf(IsSecureEventInputEnabled(), "Secure input blocks keyboard handling.")
    let field = FocusedComposerSnapshot(
      bundleIdentifier: "com.google.Chrome", appName: "Chrome", windowTitle: "Chat",
      browserURL: "https://www.instagram.com/direct/t/1/",
      windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
      inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
      caretFrameAX: nil, axRole: "AXTextArea", isSecureField: false, isEmpty: true,
      placeholderValue: "Message...", processID: 47)
    let editor = TestComposer()
    let c = AutospeakCoordinator(config: AutospeakConfig(debounceSeconds: 0), backend: MockSuggestionBackend(),
                                 capturer: editor, inserter: editor)
    c.focusRevalidator = { field }
    await c.handleFocusUpdate(field)
    await c.pollCaptureIfNeeded()
    let token = try XCTUnwrap(c.activeDisplayedToken)
    var deliveries: [KeyboardStateMachine.KeyEvent] = []
    let state = TapState { delivery in
      deliveries.append(delivery.event)
      editor.accepted = delivery.acceptedKey
      defer { delivery.acceptedKey?.cancel() }
      await c.handleKeyEvent(delivery.event, expectedToken: delivery.expectedToken, via: editor)
    }
    state.update(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
                 activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    let proxy = try XCTUnwrap(OpaquePointer(bitPattern: 1))
    func pass(_ event: CGEvent, target: Int64) {
      event.setIntegerValueField(.eventTargetUnixProcessID, value: target)
      let flags = event.flags
      let code = event.getIntegerValueField(.keyboardEventKeycode)
      let result = handleKeyboardEvent(proxy, event.type, event, Unmanaged.passUnretained(state).toOpaque())
      XCTAssertTrue(result?.takeUnretainedValue() === event)
      XCTAssertEqual(event.flags, flags)
      XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), code)
    }
    for code: CGKeyCode in [20, 21, 23] {
      for flags: CGEventFlags in [[.maskCommand, .maskShift], [.maskControl, .maskCommand, .maskShift]] {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        event.flags = flags
        pass(event, target: 47)
        pass(event, target: 0)
      }
    }
    // The system owns the selection click, space bar and Escape.
    let click = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                     mouseCursorPosition: .zero, mouseButton: .left))
    pass(click, target: 48)
    pass(click, target: 0)
    for code: CGKeyCode in [49, 53] {
      pass(try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)), target: 48)
    }
    await Task.yield()
    XCTAssertTrue(deliveries.isEmpty)
    XCTAssertTrue(editor.inserts.isEmpty)
    XCTAssertEqual(c.activeDisplayedToken, token)
    let accepted = await Self.tab(state, target: 47)
    XCTAssertEqual(accepted?.text, token.text)
    XCTAssertEqual(deliveries, [.tab(modifiers: [])])
  }

  @MainActor func testPointerBurstsRecheckOnceAndBlockTabUntilTheHostSettles() async throws {
    try XCTSkipIf(IsSecureEventInputEnabled(), "Secure input blocks keyboard handling.")
    let proxy = try XCTUnwrap(OpaquePointer(bitPattern: 1))
    for (id, url, role) in [("com.hnc.Discord", "https://discord.com/channels/1/2", "AXTextArea"),
                            ("com.google.Chrome", "https://www.instagram.com/direct/t/1/", "AXTextArea"),
                            ("com.apple.MobileSMS", nil, "AXTextField")] {
      let field = FocusedComposerSnapshot(
        bundleIdentifier: id, appName: "Chat", windowTitle: "Chat", browserURL: url,
        windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
        inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
        caretFrameAX: nil, axRole: role, isSecureField: false, isEmpty: true,
        placeholderValue: "Message", processID: 47)
      let editor = TestComposer()
      let c = AutospeakCoordinator(config: AutospeakConfig(debounceSeconds: 0), backend: MockSuggestionBackend(),
                                   capturer: editor, inserter: editor)
      await c.handleFocusUpdate(field)
      await c.pollCaptureIfNeeded()
      let token = try XCTUnwrap(c.activeDisplayedToken)
      var deliveries: [KeyboardStateMachine.KeyEvent] = []
      let state = TapState { delivery in
        deliveries.append(delivery.event)
        if delivery.event == .mouseClick { await c.handleFocusUpdate(nil) }
      }
      func arm(_ enabled: Bool = true) {
        state.update(c, enabled: enabled, ghostRendered: true, isGhostTruncated: false,
                     activeWorkspacePID: 47, frontmostBundle: id)
      }
      func pass(_ type: CGEventType) throws {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        event.flags = []
        event.setIntegerValueField(.eventTargetUnixProcessID, value: 47)
        let result = handleKeyboardEvent(proxy, type, event, Unmanaged.passUnretained(state).toOpaque())
        XCTAssertTrue(result?.takeUnretainedValue() === event)
      }
      arm()
      for _ in 0..<80 { try pass(.scrollWheel) }
      // A queued render cannot re-enable Tab halfway through a gesture.
      arm()
      try pass(.keyDown)
      XCTAssertTrue(deliveries.isEmpty)
      XCTAssertEqual(c.activeDisplayedToken, token)
      for _ in 0..<100 where deliveries.isEmpty { try await Task.sleep(for: .milliseconds(3)) }
      XCTAssertEqual(deliveries, [.scrollOrWindowMoved])
      XCTAssertEqual(c.activeDisplayedToken, token)
      XCTAssertEqual(c.requestCount, 1)
      try pass(.leftMouseDown)
      try pass(.keyDown)
      for _ in 0..<100 where deliveries.count == 1 { try await Task.sleep(for: .milliseconds(3)) }
      XCTAssertEqual(deliveries, [.scrollOrWindowMoved, .mouseClick])
      XCTAssertNil(c.activeDisplayedToken)
      XCTAssertNil(c.activeGhostText)
      XCTAssertTrue(editor.inserts.isEmpty)
      arm(false)
    }
  }

  @MainActor func testTabDeliversOnlyTheDisplayedReplyThroughTheEditorPath() async throws {
    try XCTSkipIf(IsSecureEventInputEnabled(), "Secure input blocks keyboard handling.")
    for (id, url, role) in [("com.hnc.Discord", "https://discord.com/channels/1/2", "AXTextArea"),
                            ("com.google.Chrome", "https://www.instagram.com/direct/t/1/", "AXTextArea"),
                            ("com.apple.MobileSMS", nil, "AXTextField")] {
      for draft in [nil, "maybe"] {
        let rect = CGRect(x: 100, y: 400, width: 620, height: 40)
        let s = FocusedComposerSnapshot(
          bundleIdentifier: id, appName: "Chat", windowTitle: "Chat", browserURL: url,
          windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650), inputFrameAX: rect,
          caretFrameAX: CGRect(x: 150, y: 410, width: 0, height: 17), axRole: role,
          isSecureField: false, isEmpty: draft == nil, draft: draft, placeholderValue: "Message", processID: 47)
        var config = AutospeakConfig(debounceSeconds: 0)
        config.conversation.continueWhileTyping = true
        let editor = TestComposer()
        let c = AutospeakCoordinator(config: config, backend: MockSuggestionBackend(), capturer: editor, inserter: editor)
        c.focusRevalidator = { s }
        await c.handleFocusUpdate(s)
        await c.pollCaptureIfNeeded()
        let text = try XCTUnwrap(c.activeGhostText)
        XCTAssertEqual(text, draft == nil ? "yeah i get that" : " if that works")
        let state = TapState { delivery in
          editor.accepted = delivery.acceptedKey
          defer { delivery.acceptedKey?.cancel() }
          await c.handleKeyEvent(delivery.event, expectedToken: delivery.expectedToken,
                                 isGhostTruncated: delivery.isGhostTruncated, via: editor)
        }
        state.update(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
                     activeWorkspacePID: id == "com.hnc.Discord" ? -1 : 47, frontmostBundle: id)
        let wrongHost = await Self.tab(state, target: 48)
        XCTAssertEqual(wrongHost?.code, 48)
        XCTAssertTrue(editor.inserts.isEmpty)
        let first = await Self.tab(state, target: id == "com.hnc.Discord" ? 0 : 47)
        if role == "AXTextArea" {
          XCTAssertEqual(first?.code, 0)
          XCTAssertEqual(first?.text, text)
        } else {
          XCTAssertNil(first)
        }
        let duplicate = await Self.tab(state, target: 47)
        XCTAssertEqual(duplicate?.code, 48)
        for _ in 0..<100 where editor.inserts.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(editor.inserts, [text])
        XCTAssertFalse(c.isGhostVisible)
      }
    }
  }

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

  @MainActor func testNativeReadbackWaitsForTheEditWithoutWritingTwice() async {
    for status: AXError in [.success, .cannotComplete, .failure, .invalidUIElement, .apiDisabled] {
      XCTAssertFalse(TextInsertionService.allowsFallback(after: status))
    }
    for status: AXError in [.attributeUnsupported, .notImplemented, .illegalArgument] {
      XCTAssertTrue(TextInsertionService.allowsFallback(after: status))
    }
    let expected = "I can be there at 8"
    var delayed = ["I can", "I can\n", expected]
    let verified = await TextInsertionService.checkEdit(expected: expected, draft: "I can", key: nil,
      allowNewline: false, delays: [.zero, .zero, .zero]) { delayed.removeFirst() }
    XCTAssertEqual(verified, .verified)
    XCTAssertTrue(delayed.isEmpty)
    let changed = await TextInsertionService.checkEdit(expected: expected, draft: nil, key: nil, delays: [.zero]) {
      "I’m typing my own answer"
    }
    XCTAssertEqual(changed, .editorChanged)
    let pending = await TextInsertionService.checkEdit(expected: expected, draft: "I can", key: nil, delays: [.zero]) {
      "I can"
    }
    XCTAssertEqual(pending, .failed)
  }

  @MainActor func testDiscordReadbackDistinguishesReformattedEmojiFromAnEmptyEditor() async throws {
    let gate = AcceptedKeyText(processID: 42)
    let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
    event.flags = []
    let expected = "that was wild 😭"
    XCTAssertTrue(gate.authorize(expected, processID: 42))
    XCTAssertFalse(gate.wasApplied)
    XCTAssertTrue(gate.applyIfApproved(to: event) { true })
    XCTAssertTrue(gate.wasApplied)
    XCTAssertFalse(gate.applyIfApproved(to: event) { true })
    let empty = "\u{feff}\n"
    let discord = "that was wild \n\n:sob:\n\u{feff}\n\u{feff}\n"
    for (samples, expectedResult, checks) in [
      ([expected], InsertionResult.verified, 1),
      ([expected + "\n"], .verified, 1),
      ([empty, "", expected], .verified, 3),
      ([discord], .editorChanged, 1),
      ([empty, discord], .editorChanged, 2),
      (["other text"], .editorChanged, 1),
      (["", empty, "\u{200b}\n"], .failed, 3)
    ] {
      var reads = 0
      let result = await TextInsertionService.checkEdit(
        expected: expected, draft: nil, key: gate, delays: [.zero, .zero, .zero]
      ) {
        defer { reads += 1 }
        return samples.indices.contains(reads) ? samples[reads] : nil
      }
      XCTAssertEqual(result, expectedResult)
      XCTAssertEqual(reads, checks)
    }
    let unchanged = await TextInsertionService.checkEdit(
      expected: expected, draft: "that", key: gate, delays: [.zero, .zero]
    ) { "that\n" }
    XCTAssertEqual(unchanged, .failed)
    var checks = 0
    let lost = await TextInsertionService.checkEdit(
      expected: expected, draft: nil, key: gate, delays: [.zero, .zero]
    ) {
      checks += 1
      return checks == 1 ? nil : expected
    }
    XCTAssertEqual(lost, .failed)
    XCTAssertEqual(checks, 1)
  }

  @MainActor func testDiscordCannotAttributeAnEditToAnUnappliedKey() async throws {
    for code: CGKeyCode in [48, 51] {
      let gate = AcceptedKeyText(processID: 42)
      let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
      event.flags = []
      XCTAssertTrue(gate.authorize("sample", processID: 42))
      XCTAssertFalse(gate.applyIfApproved(to: event) { code != 48 })
      XCTAssertFalse(gate.wasApplied)
      let result = await TextInsertionService.checkEdit(
        expected: "sample", draft: nil, key: gate, delays: [.zero]
      ) {
        XCTFail("Readback must wait for the accepting event")
        return "sample"
      }
      XCTAssertEqual(result, .failed)
    }
  }

  func testCancellingDuringTheFinalTargetCheckCannotApplyText() throws {
    let gate = AcceptedKeyText(processID: 42)
    let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
    event.flags = []
    XCTAssertTrue(gate.authorize("sample", processID: 42))
    XCTAssertFalse(gate.applyIfApproved(to: event) {
      gate.cancel()
      return true
    })
    XCTAssertFalse(gate.wasApplied)
    XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), 48)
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
