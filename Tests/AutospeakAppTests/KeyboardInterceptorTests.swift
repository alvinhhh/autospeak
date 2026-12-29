import CoreGraphics
import Carbon
import XCTest
import AutospeakCore
@testable import AutospeakApp

@MainActor private final class TestComposer: WindowContextCapturing, TextInserting {
  var accepted: AcceptedKeyText?
  var failReadbackAfter: AsyncStream<Void>?
  var inserts: [String] = []
  var message = "What did you think of the show?"
  var readsBeforeGap: Int?

  func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
    if let readsBeforeGap {
      guard readsBeforeGap > 0 else { throw AutospeakError.captureUnavailable("List unavailable") }
      self.readsBeforeGap = readsBeforeGap - 1
    }
    return .init(transcript: "", page: .init(messages: [.init(message, author: .other)]))
  }

  func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
    if let accepted {
      guard accepted.authorize(text, processID: snapshot.processID) else { return false }
      // The web editor confirms the mutation only after the original key returns.
      if let failReadbackAfter {
        for await _ in failReadbackAfter {}
        return false
      }
      try? await Task.sleep(for: .milliseconds(30))
    }
    inserts.append(text)
    return true
  }
}

private extension TapState {
  @MainActor func updateFixture(_ c: AutospeakCoordinator, enabled: Bool, ghostRendered: Bool,
                                isGhostTruncated: Bool, activeWorkspacePID: Int32, frontmostBundle: String?,
                                transitioningTo pending: FocusedComposerSnapshot? = nil,
                                secureInputEnabled: Bool = false) {
    update(c, enabled: enabled, ghostRendered: ghostRendered, isGhostTruncated: isGhostTruncated,
           activeWorkspacePID: activeWorkspacePID, frontmostBundle: frontmostBundle, transitioningTo: pending,
           isSecureInputEnabled: { secureInputEnabled })
  }
}

final class KeyboardInterceptorTests: XCTestCase {
  // Exercise the event handler with in-memory fixtures. Never install a tap or post a key.
  private static func key(_ state: TapState, _ code: CGKeyCode, _ type: CGEventType = .keyDown,
                          flags: CGEventFlags = [], repeated: Bool = false, pid: Int64 = 47,
                          secureInputEnabled: Bool = false) throws -> Int64? {
    let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: type != .keyUp))
    event.flags = flags
    event.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    let result = processKeyboardEvent(type, event, state: state, isSecureInputEnabled: { secureInputEnabled })
    guard let result else { return nil }
    XCTAssertTrue(result.takeUnretainedValue() === event)
    XCTAssertEqual(event.flags, flags)
    return event.getIntegerValueField(.keyboardEventKeycode)
  }

  @MainActor private static func nativeComposer() async throws
    -> (AutospeakCoordinator, TestComposer, FocusedComposerSnapshot) {
    let field = FocusedComposerSnapshot(
      bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Chat",
      windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
      inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
      axRole: "AXTextField", isSecureField: false, isEmpty: true,
      placeholderValue: "iMessage", processID: 47)
    let editor = TestComposer()
    let c = AutospeakCoordinator(backend: MockSuggestionBackend(), capturer: editor, inserter: editor)
    await c.handleFocusUpdate(field)
    return (c, editor, field)
  }

  @MainActor func testSecureInputUpdateDisarmsAnAlreadyHeldShortcut() async throws {
    let (c, _, field) = try await Self.nativeComposer()
    let state = TapState { _ in }
    func render(secureInputEnabled: Bool) {
      state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                          activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier,
                          secureInputEnabled: secureInputEnabled)
    }
    render(secureInputEnabled: false)
    XCTAssertNil(try Self.key(state, 15, flags: .maskAlternate))
    render(secureInputEnabled: true)
    XCTAssertEqual(try Self.key(state, 2, flags: .maskAlternate), 2)
    XCTAssertEqual(try Self.key(state, 15, flags: .maskAlternate, repeated: true), 15)
    XCTAssertEqual(try Self.key(state, 15, .keyUp), 15)
    render(secureInputEnabled: false)
    XCTAssertNil(try Self.key(state, 2, flags: .maskAlternate))
    XCTAssertNil(try Self.key(state, 2, .keyUp))
  }

  @MainActor func testSecureInputAtEntryPassesThroughAndClearsAnAlreadyHeldShortcut() async throws {
    let (c, editor, field) = try await Self.nativeComposer()
    let delivered = XCTestExpectation(description: "Original shortcut delivered")
    delivered.assertForOverFulfill = true
    var events: [KeyboardStateMachine.KeyEvent] = []
    let state = TapState { delivery in
      events.append(delivery.event)
      delivered.fulfill()
    }
    state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                        activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    XCTAssertNil(try Self.key(state, 15, flags: .maskAlternate))
    let result = await XCTWaiter.fulfillment(of: [delivered], timeout: 1)
    XCTAssertEqual(result, .completed)
    XCTAssertEqual(try Self.key(state, 2, flags: .maskAlternate, secureInputEnabled: true), 2)
    // Secure entry must discard the old press even when its release arrives later.
    XCTAssertEqual(try Self.key(state, 15, .keyUp), 15)
    for type: CGEventType in [.keyUp, .flagsChanged, .leftMouseDown, .scrollWheel] {
      XCTAssertEqual(try Self.key(state, 15, type, flags: .maskAlternate, secureInputEnabled: true), 15)
    }
    await Task.yield()
    XCTAssertEqual(events, [.keyR(modifiers: .option)])
    XCTAssertTrue(editor.inserts.isEmpty)
  }

  @MainActor func testSecureInputIsCheckedAgainBeforeApplyingAnApprovedEdit() async throws {
    let field = Self.discordField()
    let editor = TestComposer()
    let c = AutospeakCoordinator(config: AutospeakConfig(debounceSeconds: 0), backend: MockSuggestionBackend(),
                                 capturer: editor, inserter: editor)
    await c.handleFocusUpdate(field)
    await c.pollCaptureIfNeeded()
    let token = try XCTUnwrap(c.activeDisplayedToken)
    for secureBeforeEdit in [false, true] {
      let finish = AsyncStream<Void>.makeStream()
      defer { finish.continuation.finish() }
      let finished = XCTestExpectation(description: "Approved key delivery finished")
      var approval: AcceptedKeyText?
      let state = TapState { delivery in
        guard let key = delivery.acceptedKey else {
          XCTFail("Expected an editor key")
          finished.fulfill()
          return
        }
        approval = key
        XCTAssertEqual(delivery.expectedToken, token)
        XCTAssertTrue(key.authorize(token.text, processID: field.processID))
        // Keep delivery cleanup from cancelling the key before its final check.
        for await _ in finish.stream {}
        finished.fulfill()
      }
      state.updateFixture(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
                          activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
      let output = await Task.detached { () -> (consumed: Bool, code: Int64, text: String, checks: Int)? in
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true) else { return nil }
        event.flags = []
        event.setIntegerValueField(.eventTargetUnixProcessID, value: 47)
        let originalText = Array("original".utf16)
        event.keyboardSetUnicodeString(stringLength: originalText.count, unicodeString: originalText)
        var checks = 0
        let result = processKeyboardEvent(.keyDown, event, state: state, isSecureInputEnabled: {
          checks += 1
          return secureBeforeEdit && checks > 1
        })
        var chars = [UniChar](repeating: 0, count: 512)
        var length = 0
        event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
        return (result == nil, event.getIntegerValueField(.keyboardEventKeycode),
                String(decoding: chars.prefix(length), as: UTF16.self), checks)
      }.value
      let observed = try XCTUnwrap(output)
      XCTAssertEqual(observed.checks, 2)
      XCTAssertEqual(observed.consumed, secureBeforeEdit)
      XCTAssertEqual(observed.code, secureBeforeEdit ? 48 : 0)
      XCTAssertEqual(observed.text, secureBeforeEdit ? "original" : token.text)
      let key = try XCTUnwrap(approval)
      XCTAssertEqual(key.wasApplied, !secureBeforeEdit)
      XCTAssertEqual(key.wasRejected, secureBeforeEdit)
      XCTAssertEqual(try Self.key(state, 48, .keyUp, secureInputEnabled: secureBeforeEdit), secureBeforeEdit ? 48 : 0)
      finish.continuation.finish()
      let result = await XCTWaiter.fulfillment(of: [finished], timeout: 1)
      XCTAssertEqual(result, .completed)
    }
    XCTAssertTrue(editor.inserts.isEmpty)
  }

  func testShortcutMappingPreservesUSFixturesAndFixedKeysWithoutALayout() throws {
    func action(_ code: CGKeyCode, _ flags: CGEventFlags = [],
                layout: ShortcutLayout? = nil) throws -> KeyboardStateMachine.KeyEvent {
      let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
      event.flags = flags
      if let layout { return keyboardAction(for: event, type: .keyDown, layout: layout) }
      return keyboardAction(for: event, type: .keyDown)
    }
    XCTAssertEqual(try action(2, .maskAlternate), .keyD(modifiers: .option))
    XCTAssertEqual(try action(15, .maskAlternate), .keyR(modifiers: .option))
    let numbers: [CGKeyCode] = [18, 19, 20, 21, 23]
    for (index, code) in numbers.enumerated() {
      XCTAssertEqual(try action(code), .numberKey(index + 1, modifiers: []))
      XCTAssertEqual(try action(code, layout: .unavailable), .otherPrintableOrEditingKey)
    }
    for code: CGKeyCode in [2, 15] {
      XCTAssertEqual(try action(code, .maskAlternate, layout: .unavailable), .otherPrintableOrEditingKey)
    }
    XCTAssertEqual(try action(48, .maskAlternate, layout: .unavailable), .tab(modifiers: .option))
    XCTAssertEqual(try action(36, layout: .unavailable), .returnOrEnter)
    XCTAssertEqual(try action(76, layout: .unavailable), .returnOrEnter)
    XCTAssertEqual(try action(36, .maskShift, layout: .unavailable), .otherPrintableOrEditingKey)
    XCTAssertEqual(try action(53, layout: .unavailable), .escape)
    let alternate = ShortcutLayout(optionProducesText: { _ in false }) { code in
      switch code {
      case 4: return "d"
      case 18: return "&"
      case 20: return "\""
      case 26: return "3"
      case 83: return "1" // keypad
      default: return nil
      }
    }
    XCTAssertEqual(try action(4, .maskAlternate, layout: alternate), .otherPrintableOrEditingKey)
    XCTAssertEqual(try action(83, layout: alternate), .otherPrintableOrEditingKey)
    XCTAssertEqual(try action(26, layout: alternate), .numberKey(3, modifiers: []))
    for flags: CGEventFlags in [[.maskCommand, .maskShift], [.maskControl, .maskCommand, .maskShift]] {
      for code: CGKeyCode in [20, 21, 23] {
        XCTAssertTrue(try action(code, flags, layout: .unavailable).isScreenshotShortcut)
        XCTAssertTrue(try action(code, flags, layout: alternate).isScreenshotShortcut)
      }
      XCTAssertTrue(try action(26, flags, layout: alternate).isScreenshotShortcut)
      XCTAssertFalse(try action(20, flags.union(.maskAlternate), layout: alternate).isScreenshotShortcut)
    }
  }

  @MainActor func testDvorakChordsFollowTheLayoutButHeldKeysKeepTheirOriginalPress() async throws {
    let (c, _, field) = try await Self.nativeComposer()
    let dvorak = ShortcutLayout { code in
      switch code {
      case 2: return "e" // Option-E starts composition on the physical US D key.
      case 4: return "d"
      case 15: return "p"
      case 31: return "r"
      default: return nil
      }
    }
    var events: [KeyboardStateMachine.KeyEvent] = []
    let state = TapState(layout: dvorak) { delivery in
      if delivery.event != .otherPrintableOrEditingKey { events.append(delivery.event) }
    }
    state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                 activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    XCTAssertEqual(try Self.key(state, 2, flags: .maskAlternate), 2)
    XCTAssertEqual(try Self.key(state, 15, flags: .maskAlternate), 15)
    XCTAssertEqual(try Self.key(state, 4, flags: [.maskAlternate, .maskShift]), 4)
    XCTAssertNil(try Self.key(state, 4, flags: .maskAlternate))
    state.setLayout(.us)
    XCTAssertEqual(try Self.key(state, 57, .flagsChanged, flags: [.maskAlternate, .maskAlphaShift]), 57)
    XCTAssertNil(try Self.key(state, 4, flags: .maskAlternate, repeated: true))
    XCTAssertNil(try Self.key(state, 4, .keyUp))
    XCTAssertEqual(try Self.key(state, 4, flags: .maskAlternate), 4)
    state.setLayout(dvorak)
    XCTAssertNil(try Self.key(state, 31, flags: .maskAlternate))
    state.setLayout(.unavailable)
    XCTAssertNil(try Self.key(state, 31, flags: .maskAlternate, repeated: true))
    XCTAssertEqual(try Self.key(state, 58, .flagsChanged), 58)
    XCTAssertEqual(try Self.key(state, 31, repeated: true), 31)
    XCTAssertEqual(try Self.key(state, 31, .keyUp), 31)
    XCTAssertEqual(try Self.key(state, 15, flags: .maskAlternate), 15)
    for _ in 0..<100 where events.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
    XCTAssertEqual(events.filter { $0 == .keyD(modifiers: .option) }.count, 1)
    XCTAssertEqual(events.filter { $0 == .keyR(modifiers: .option) }.count, 1)
  }

  @MainActor func testDetailsOnlyAcceptsAnUnmodifiedDigitAndKeepsTheReleaseAfterALayoutChange() async throws {
    let (c, _, field) = try await Self.nativeComposer()
    await c.handleKeyEvent(.keyD(modifiers: .option))
    let token = try XCTUnwrap(c.currentDisplayedTokens.first)
    let symbols = ShortcutLayout { code in
      switch code {
      case 18: return "&"
      case 19: return "1"
      default: return nil
      }
    }
    var deliveries: [InterceptedKeyDelivery] = []
    let state = TapState(layout: symbols) { deliveries.append($0) }
    func render() {
      state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                   activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    }
    render()
    XCTAssertEqual(try Self.key(state, 18), 18)
    XCTAssertEqual(try Self.key(state, 18, .keyUp), 18)
    for _ in 0..<100 where deliveries.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
    XCTAssertEqual(deliveries.map(\.event), [.otherPrintableOrEditingKey])
    render()
    XCTAssertEqual(try Self.key(state, 20, flags: [.maskCommand, .maskShift]), 20)
    XCTAssertNil(try Self.key(state, 19))
    state.setLayout(.unavailable)
    XCTAssertNil(try Self.key(state, 19, repeated: true))
    XCTAssertNil(try Self.key(state, 19, .keyUp))
    render()
    XCTAssertEqual(try Self.key(state, 19), 19)
    for _ in 0..<100 where deliveries.count < 3 { try await Task.sleep(for: .milliseconds(2)) }
    XCTAssertEqual(deliveries.compactMap(\.expectedToken), [token])
    XCTAssertEqual(deliveries.filter { $0.event == .numberKey(1, modifiers: []) }.count, 1)
  }

  @MainActor func testHoldingShortcutDoesNotRepeatRefreshOrChangeTheSelectedReply() async throws {
    let (c, editor, field) = try await Self.nativeComposer()
    await c.handleKeyEvent(.keyR(modifiers: .option))
    let token = try XCTUnwrap(c.activeDisplayedToken)
    var deliveries = [InterceptedKeyDelivery]()
    let state = TapState { deliveries.append($0) }
    func render(_ visible: Bool) {
      state.updateFixture(c, enabled: true, ghostRendered: visible, isGhostTruncated: false,
                   activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    }
    render(true)
    XCTAssertNil(try Self.key(state, 48))
    render(false)
    XCTAssertNil(try Self.key(state, 48, repeated: true))
    // A second held key and another render must not lose the first press.
    XCTAssertNil(try Self.key(state, 15, flags: .maskAlternate))
    render(true)
    XCTAssertNil(try Self.key(state, 15, flags: .maskAlternate, repeated: true))
    XCTAssertNil(try Self.key(state, 48, repeated: true))
    XCTAssertNil(try Self.key(state, 15, .keyUp))
    XCTAssertNil(try Self.key(state, 48, .keyUp, flags: .maskShift, pid: 0))
    XCTAssertEqual(try Self.key(state, 48, .keyUp), 48)
    render(false)
    XCTAssertEqual(try Self.key(state, 48, repeated: true), 48)
    for _ in 0..<100 where deliveries.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
    XCTAssertEqual(deliveries.count, 2)
    XCTAssertEqual(deliveries.filter { $0.event == .keyR(modifiers: .option) }.count, 1)
    XCTAssertEqual(deliveries.first { $0.event == .tab(modifiers: []) }?.expectedToken, token)
    XCTAssertTrue(editor.inserts.isEmpty)
  }

  @MainActor func testNativeRepeatsAndChangedModifiersCannotBecomeShortcuts() async throws {
    let (c, _, field) = try await Self.nativeComposer()
    await c.handleKeyEvent(.keyR(modifiers: .option))
    XCTAssertNotNil(c.activeDisplayedToken)
    var deliveries = [InterceptedKeyDelivery]()
    let state = TapState { deliveries.append($0) }
    func render(_ visible: Bool, frontmost: Int32 = 47) {
      state.updateFixture(c, enabled: true, ghostRendered: visible, isGhostTruncated: false,
                   activeWorkspacePID: frontmost, frontmostBundle: field.bundleIdentifier)
    }
    render(false)
    XCTAssertEqual(try Self.key(state, 48), 48)
    render(true)
    XCTAssertEqual(try Self.key(state, 48, repeated: true), 48)
    XCTAssertEqual(try Self.key(state, 48, .keyUp), 48)
    for code: CGKeyCode in [2, 15] {
      XCTAssertEqual(try Self.key(state, code, flags: .maskAlternate, repeated: true), Int64(code))
      XCTAssertEqual(try Self.key(state, code, flags: [.maskAlternate, .maskSecondaryFn]), Int64(code))
      XCTAssertNil(try Self.key(state, code, flags: .maskAlternate))
      XCTAssertEqual(try Self.key(state, code, repeated: true), Int64(code))
      XCTAssertEqual(try Self.key(state, code, .keyUp), Int64(code))
    }
    // Missed releases must not steal a new native press, even across tap interruptions.
    XCTAssertNil(try Self.key(state, 2, flags: .maskAlternate))
    XCTAssertEqual(try Self.key(state, 2), 2)
    XCTAssertEqual(try Self.key(state, 2, .keyUp), 2)
    for interruption: CGEventType in [.tapDisabledByTimeout, .tapDisabledByUserInput] {
      XCTAssertNil(try Self.key(state, 15, flags: .maskAlternate))
      _ = try Self.key(state, 15, interruption)
      XCTAssertEqual(try Self.key(state, 15, flags: .maskAlternate, repeated: true), 15)
      XCTAssertEqual(try Self.key(state, 15, .keyUp), 15)
    }
    XCTAssertNil(try Self.key(state, 2, flags: .maskAlternate))
    XCTAssertEqual(try Self.key(state, 2, .keyUp, pid: 48), 2)
    XCTAssertNil(try Self.key(state, 2, flags: .maskAlternate))
    render(false, frontmost: 48)
    render(false)
    XCTAssertEqual(try Self.key(state, 2, .keyUp), 2)
    for _ in 0..<100 where deliveries.count < 8 { try await Task.sleep(for: .milliseconds(2)) }
    XCTAssertEqual(deliveries.filter { $0.event == .keyD(modifiers: .option) }.count, 4)
    XCTAssertEqual(deliveries.filter { $0.event == .keyR(modifiers: .option) }.count, 3)
    XCTAssertTrue(deliveries.allSatisfy { $0.expectedToken == nil && $0.acceptedKey == nil })
    XCTAssertFalse(deliveries.contains { $0.event == .tab(modifiers: []) })
  }

  @MainActor func testDeletingWithDetailsOpenDisarmsNumbersWithoutInterceptingEditing() async throws {
    let (c, _, field) = try await Self.nativeComposer()
    await c.handleKeyEvent(.keyD(modifiers: .option))
    XCTAssertTrue(c.isDetailsOpen)
    XCTAssertFalse(c.currentDisplayedTokens.isEmpty)
    var deliveries = [InterceptedKeyDelivery]()
    var acknowledged = XCTestExpectation(description: "Edit delivered")
    let state = TapState {
      deliveries.append($0)
      if $0.event == .otherPrintableOrEditingKey { acknowledged.fulfill() }
    }
    @MainActor func waitForEdit() async {
      let result = await XCTWaiter.fulfillment(of: [acknowledged], timeout: 1)
      XCTAssertEqual(result, .completed)
      acknowledged = XCTestExpectation(description: "Edit delivered")
    }
    func render() {
      state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                   activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    }
    for code: CGKeyCode in [51, 117] {
      for flags: CGEventFlags in [[], .maskAlternate, .maskCommand, .maskShift, .maskControl, .maskSecondaryFn] {
        render()
        XCTAssertEqual(try Self.key(state, code, flags: flags), Int64(code))
        // Replay the stale Details render before the main actor can dismiss it.
        render()
        XCTAssertEqual(try Self.key(state, code, flags: flags, repeated: true), Int64(code))
        XCTAssertEqual(try Self.key(state, code, .keyUp, flags: flags), Int64(code))
        render()
        XCTAssertEqual(try Self.key(state, 18), 18)
        XCTAssertEqual(try Self.key(state, 18, .keyUp), 18)
        await waitForEdit()
      }
    }
    render()
    XCTAssertEqual(try Self.key(state, 18, repeated: true), 18)
    XCTAssertEqual(try Self.key(state, 18, .keyUp), 18)
    await waitForEdit()
    render()
    XCTAssertNil(try Self.key(state, 18))
    XCTAssertNil(try Self.key(state, 18, repeated: true))
    XCTAssertEqual(try Self.key(state, 51), 51)
    XCTAssertEqual(try Self.key(state, 51, .keyUp), 51)
    XCTAssertNil(try Self.key(state, 18, .keyUp))
    for _ in 0..<100 where deliveries.count < 14 { try await Task.sleep(for: .milliseconds(2)) }
    XCTAssertEqual(deliveries.compactMap(\.expectedToken), [try XCTUnwrap(c.currentDisplayedTokens.first)])
    XCTAssertEqual(deliveries.filter { $0.event == .otherPrintableOrEditingKey }.count, 13)
    XCTAssertTrue(deliveries.filter { $0.event == .otherPrintableOrEditingKey }
      .allSatisfy { $0.expectedDetailsSession == nil })
  }

  @MainActor func testQueuedShortcutsCannotActOnReopenedDetailsInTheSameField() async throws {
    try await checkQueuedDetailsShortcuts(initiallyOpen: true)
  }

  @MainActor func testQueuedShortcutsFromClosedDetailsCannotActOnANewPanel() async throws {
    try await checkQueuedDetailsShortcuts(initiallyOpen: false)
  }

  @MainActor private func checkQueuedDetailsShortcuts(initiallyOpen: Bool) async throws {
    let (c, editor, field) = try await Self.nativeComposer()
    await c.handleKeyEvent(initiallyOpen ? .keyD(modifiers: .option) : .keyR(modifiers: .option))
    let original = c.detailsSession
    XCTAssertEqual(original.isOpen, initiallyOpen)
    let token = try XCTUnwrap(initiallyOpen ? c.currentDisplayedTokens.first : c.activeDisplayedToken)
    // Buffer the intercepted events until a different panel owns the same field.
    let queued = XCTestExpectation(description: "Captured shortcuts and Escape")
    queued.expectedFulfillmentCount = 4
    var deliveries: [InterceptedKeyDelivery] = []
    let state = TapState { delivery in
      deliveries.append(delivery)
      queued.fulfill()
    }
    func render() {
      state.updateFixture(c, enabled: true, ghostRendered: !initiallyOpen, isGhostTruncated: !initiallyOpen,
                   activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    }
    render()
    for code: CGKeyCode in [2, 15] {
      XCTAssertNil(try Self.key(state, code, flags: .maskAlternate))
      XCTAssertNil(try Self.key(state, code, .keyUp))
    }
    let reply: CGKeyCode = initiallyOpen ? 18 : 48
    XCTAssertNil(try Self.key(state, reply))
    XCTAssertNil(try Self.key(state, reply, .keyUp))
    render()
    XCTAssertEqual(try Self.key(state, 53), 53)
    let result = await XCTWaiter.fulfillment(of: [queued], timeout: 1)
    XCTAssertEqual(result, .completed)
    XCTAssertEqual(deliveries.compactMap(\.expectedToken), [token])
    XCTAssertTrue(deliveries.allSatisfy { $0.expectedDetailsSession == original })

    if initiallyOpen {
      c.closeDetails(in: original)
      await c.handleKeyEvent(.keyD(modifiers: .option))
    } else {
      // A separate preview opens Details without replacing the reply generation.
      await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token, isGhostTruncated: true)
      XCTAssertTrue(c.currentDisplayedTokens.contains(token))
    }
    let replacement = c.detailsSession
    XCTAssertTrue(replacement.isOpen)
    XCTAssertNotEqual(replacement, original)
    XCTAssertEqual(c.activeSnapshot?.focusToken, field.focusToken)
    let rows = c.currentDisplayedTokens
    for delivery in deliveries {
      let action = await c.handleKeyEvent(delivery.event, expectedToken: delivery.expectedToken,
                                          expectedDetailsSession: delivery.expectedDetailsSession,
                                          isGhostTruncated: delivery.isGhostTruncated)
      XCTAssertEqual(action, .passThrough)
      XCTAssertEqual(c.detailsSession, replacement)
      XCTAssertEqual(c.currentDisplayedTokens, rows)
    }
    XCTAssertTrue(editor.inserts.isEmpty)
  }

  @MainActor func testQueuedShortcutsAndEditsStayInTheirOriginalEditor() async throws {
    let (first, _, a) = try await Self.nativeComposer()
    let (second, _, b) = try await Self.nativeComposer()
    XCTAssertNotEqual(a.focusToken, b.focusToken)
    await first.handleKeyEvent(.keyD(modifiers: .option))
    XCTAssertTrue(first.isDetailsOpen)
    let received = XCTestExpectation(description: "Both off-screen shortcuts reached the second editor")
    received.expectedFulfillmentCount = 2
    received.assertForOverFulfill = true
    var events: [KeyboardStateMachine.KeyEvent] = []
    let state = TapState { delivery in
      events.append(delivery.event)
      received.fulfill()
    }
    func queueShortcuts(_ c: AutospeakCoordinator) throws {
      state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                   activeWorkspacePID: 47, frontmostBundle: a.bundleIdentifier)
      for code: CGKeyCode in [15, 2] {
        XCTAssertNil(try Self.key(state, code, flags: .maskAlternate))
        XCTAssertNil(try Self.key(state, code, .keyUp))
      }
    }
    // Switch the tap to another editor with the same PID before yielding.
    try queueShortcuts(first)
    XCTAssertEqual(try Self.key(state, 51), 51)
    try queueShortcuts(second)
    let result = await XCTWaiter.fulfillment(of: [received], timeout: 1)
    XCTAssertEqual(result, .completed)
    XCTAssertEqual(events.count, 2)
    XCTAssertTrue(events.contains(.keyD(modifiers: .option)))
    XCTAssertTrue(events.contains(.keyR(modifiers: .option)))
    XCTAssertEqual(second.activeSnapshot?.focusToken, b.focusToken)
  }

  @MainActor func testUnverifiedReplyPassesKeysThroughAndRetiresOnInput() async throws {
    for keyCode: CGKeyCode in [53, 51, 36, 48] {
      let field = FocusedComposerSnapshot(
        bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Chat", windowID: 1,
        windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
        inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
        axRole: "AXTextField", isSecureField: false, isEmpty: true, placeholderValue: "iMessage", processID: 47)
      let editor = TestComposer()
      editor.readsBeforeGap = 1
      var config = AutospeakConfig(debounceSeconds: 0)
      config.conversation.instantSuggestions = false
      let c = AutospeakCoordinator(config: config, backend: MockSuggestionBackend(), capturer: editor, inserter: editor)
      await c.handleFocusUpdate(field)
      await c.pollCaptureIfNeeded()
      XCTAssertTrue(c.awaitingReplyVerification)
      XCTAssertFalse(c.isBusy)
      XCTAssertTrue(c.currentDisplayedTokens.isEmpty)
      let key = XCTestExpectation(description: "Pass the key to the editor and retire the hidden reply")
      key.assertForOverFulfill = true
      let state = TapState { delivery in
        XCTAssertNil(delivery.acceptedKey)
        XCTAssertNil(delivery.expectedToken)
        _ = await c.handleKeyEvent(delivery.event, expectedDetailsSession: delivery.expectedDetailsSession,
                                   sendOrigin: delivery.sendOrigin)
        key.fulfill()
      }
      state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                          activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
      XCTAssertEqual(try Self.key(state, keyCode), Int64(keyCode))
      XCTAssertEqual(try Self.key(state, keyCode, .keyUp), Int64(keyCode))
      let result = await XCTWaiter.fulfillment(of: [key], timeout: 2)
      XCTAssertEqual(result, .completed)
      XCTAssertFalse(c.awaitingReplyVerification)
      XCTAssertTrue(editor.inserts.isEmpty)
    }
  }

  @MainActor func testIdleEscapeReachesTheDraftAndPassesThrough() async throws {
    let focus = UUID()
    func field(_ draft: String) -> FocusedComposerSnapshot {
      .init(focusToken: focus, bundleIdentifier: "com.hnc.Discord", appName: "Discord", windowTitle: "Chat",
            windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
            inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
            caretFrameAX: nil, axRole: "AXTextArea", isSecureField: false, isEmpty: false,
            draft: draft, placeholderValue: "Message", processID: 47)
    }
    let editor = TestComposer()
    let c = AutospeakCoordinator(backend: MockSuggestionBackend(), capturer: editor, inserter: editor)
    c.config.conversation.continueWhileTyping = true
    for nextEdit in [false, true] {
      let initial = field("maybe a movue")
      await c.handleFocusUpdate(initial)
      let session = c.detailsSession
      let key = XCTestExpectation(description: "Dismiss cached draft endings")
      key.assertForOverFulfill = true
      let state = TapState { delivery in
        XCTAssertEqual(delivery.event, .escape)
        XCTAssertEqual(delivery.expectedDetailsSession, session)
        XCTAssertNil(delivery.sendOrigin)
        key.fulfill()
      }
      state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                          activeWorkspacePID: 47, frontmostBundle: initial.bundleIdentifier)
      // The editor can advance before the tap's next render.
      if nextEdit {
        await c.handleFocusUpdate(field("maybe a movie"))
        XCTAssertNotEqual(c.detailsSession, session)
      }
      XCTAssertEqual(try Self.key(state, 53), 53)
      XCTAssertEqual(try Self.key(state, 53, .keyUp), 53)
      let result = await XCTWaiter.fulfillment(of: [key], timeout: 1)
      XCTAssertEqual(result, .completed)
    }
    XCTAssertTrue(editor.inserts.isEmpty)
  }

  @MainActor func testReturnObservesOnlyTheActiveDraftAndAlwaysPassesThrough() async throws {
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
      XCTAssertNil(delivery.expectedDetailsSession)
      origins.append(delivery.sendOrigin)
      keys.fulfill()
    }
    state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                 activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    for (code, flags, pid) in [(CGKeyCode(36), CGEventFlags.maskShift, Int64(47)), (36, [], 48),
                               (36, [], 47), (76, [], 47)] {
      let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
      event.flags = flags
      event.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
      let result = processKeyboardEvent(.keyDown, event, state: state, isSecureInputEnabled: { false })
      XCTAssertTrue(result?.takeUnretainedValue() === event)
      XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), Int64(code))
      XCTAssertEqual(event.flags, flags)
    }
    let result = await XCTWaiter.fulfillment(of: [keys], timeout: 1)
    XCTAssertEqual(result, .completed)
    XCTAssertEqual(origins, [origin, origin])
    XCTAssertTrue(editor.inserts.isEmpty)
  }

  // Drive the same event handler used by the session tap without installing a tap or
  // posting an event. A key sent directly to a process can bypass the session tap.
  private nonisolated static func tab(_ state: TapState, target: Int64) async -> (code: Int64, text: String)? {
    await editorKey(state, code: 48, flags: [], target: target)
  }

  private nonisolated static func editorKey(_ state: TapState, code: CGKeyCode, flags: CGEventFlags,
                                           target: Int64) async -> (code: Int64, text: String)? {
    await Task.detached {
      guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) else { return nil }
      event.flags = flags
      event.setIntegerValueField(.eventTargetUnixProcessID, value: target)
      let result = withExtendedLifetime(state) {
        processKeyboardEvent(.keyDown, event, state: state, isSecureInputEnabled: { false })
      }
      guard let result else { return nil }
      let delivered = result.takeUnretainedValue()
      var chars = [UniChar](repeating: 0, count: 512)
      var length = 0
      delivered.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
      return (delivered.getIntegerValueField(.keyboardEventKeycode), String(decoding: chars.prefix(length), as: UTF16.self))
    }.value
  }

  @MainActor func testShiftedDigitInsertsOnlyWhileItsLayoutStillMatches() async throws {
    let layout = ShortcutLayout(shifted: { $0 == 18 ? "1" : nil }) { $0 == 18 ? "&" : nil }
    let field = Self.discordField()
    let editor = TestComposer()
    let c = AutospeakCoordinator(backend: MockSuggestionBackend(), capturer: editor, inserter: editor)
    c.focusRevalidator = { field }
    await c.handleFocusUpdate(field)
    await c.handleKeyEvent(.keyD(modifiers: .option))
    let first = try XCTUnwrap(c.currentDisplayedTokens.first)
    for changeLayout in [false, true] {
      weak var current: TapState?
      let state = TapState(layout: layout) { delivery in
        XCTAssertEqual(delivery.event, .numberKey(1, modifiers: []))
        XCTAssertEqual(delivery.expectedToken, first)
        guard let approval = delivery.acceptedKey else { return XCTFail("Expected an editor key") }
        if changeLayout { current?.setLayout(.us) }
        XCTAssertTrue(approval.authorize(first.text, processID: 47))
        for _ in 0..<100 where !approval.wasApplied && !approval.wasRejected {
          try? await Task.sleep(for: .milliseconds(1))
        }
      }
      current = state
      state.updateFixture(c, enabled: true, ghostRendered: false, isGhostTruncated: false,
                   activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
      let key = await Self.editorKey(state, code: 18, flags: .maskShift, target: 47)
      XCTAssertEqual(key?.text, changeLayout ? nil : first.text)
      XCTAssertEqual(key?.code, changeLayout ? nil : 0)
      XCTAssertEqual(try Self.key(state, 18, .keyUp, flags: .maskShift), changeLayout ? nil : 0)
    }
  }

  private static func discordField(focus: UUID = UUID(), draft: String? = nil) -> FocusedComposerSnapshot {
    .init(focusToken: focus, bundleIdentifier: "com.hnc.Discord", appName: "Discord", windowTitle: "Chat",
          browserURL: "https://discord.com/channels/1/2",
          windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
          inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
          axRole: "AXTextArea", isSecureField: false, isEmpty: draft == nil, draft: draft,
          placeholderValue: "Message", processID: 47)
  }

  @MainActor func testBackspaceAfterRewrittenTabDismissesBeforeAnyBusyRender() async throws {
    let field = Self.discordField()
    let editor = TestComposer()
    let readback = AsyncStream<Void>.makeStream()
    defer { readback.continuation.finish() }
    editor.failReadbackAfter = readback.stream
    let c = AutospeakCoordinator(config: AutospeakConfig(debounceSeconds: 0), backend: MockSuggestionBackend(),
                                 capturer: editor, inserter: editor)
    c.focusRevalidator = { field }
    await c.handleFocusUpdate(field)
    await c.pollCaptureIfNeeded()
    let token = try XCTUnwrap(c.activeDisplayedToken)
    XCTAssertFalse(c.isBusy)
    let deleted = XCTestExpectation(description: "Backspace dismissed the pending insertion")
    let finished = XCTestExpectation(description: "Editor reported an empty readback")
    let state = TapState { delivery in
      if let key = delivery.acceptedKey { editor.accepted = key }
      await c.handleKeyEvent(delivery.event, expectedToken: delivery.expectedToken,
                             expectedDetailsSession: delivery.expectedDetailsSession, via: editor)
      switch delivery.event {
      case .otherPrintableOrEditingKey: deleted.fulfill()
      case .tab: finished.fulfill()
      default: XCTFail("Unexpected key")
      }
    }
    state.updateFixture(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
                 activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    let down = await Self.tab(state, target: 47)
    XCTAssertEqual(down?.text, token.text)
    XCTAssertTrue(c.isBusy)
    // The user can release Tab before deleting. No render has told the tap
    // that the coordinator is still waiting for the editor to confirm the text.
    XCTAssertEqual(try Self.key(state, 48, .keyUp), 0)
    XCTAssertEqual(try Self.key(state, 51), 51)
    XCTAssertEqual(try Self.key(state, 51, .keyUp), 51)
    let dismissal = await XCTWaiter.fulfillment(of: [deleted], timeout: 1)
    XCTAssertEqual(dismissal, .completed)
    XCTAssertNotEqual(c.currentGenerationID, token.generationID)
    readback.continuation.finish()
    let result = await XCTWaiter.fulfillment(of: [finished], timeout: 1)
    XCTAssertEqual(result, .completed)
    XCTAssertFalse(c.isBusy)
    XCTAssertFalse(c.isDetailsOpen)
    XCTAssertNil(c.pendingManualCopyReply)
  }

  @MainActor func testStaleTabCannotReachEditorAfterDetailsOpensWithTheSameReply() async throws {
    let field = Self.discordField()
    let editor = TestComposer()
    let c = AutospeakCoordinator(config: AutospeakConfig(debounceSeconds: 0), backend: MockSuggestionBackend(),
                                 capturer: editor, inserter: editor)
    await c.handleFocusUpdate(field)
    await c.pollCaptureIfNeeded()
    let token = try XCTUnwrap(c.activeDisplayedToken)
    XCTAssertTrue(c.usesEditorInput)
    let state = TapState { _ in XCTFail("Stale Tab reached the editor") }
    state.updateFixture(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
                 activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    // Leave the old tap snapshot in place while the coordinator opens a preview.
    await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token, isGhostTruncated: true)
    XCTAssertTrue(c.isDetailsOpen)
    XCTAssertTrue(c.currentDisplayedTokens.contains(token))
    let down = await Self.tab(state, target: 47)
    XCTAssertNil(down)
    XCTAssertNil(try Self.key(state, 48, .keyUp))
    XCTAssertTrue(editor.inserts.isEmpty)
  }

  @MainActor func testLateTabApprovalCannotFollowAnotherChatInTheSameProcess() async throws {
    try await checkLateApproval(sameEditor: false, transition: false)
  }

  @MainActor func testLateTabApprovalCannotFollowAnEditedDraftAfterRearming() async throws {
    for transition in [true, false] {
      try await checkLateApproval(sameEditor: true, transition: transition)
    }
  }

  @MainActor private func checkLateApproval(sameEditor: Bool, transition: Bool) async throws {
    let first = Self.discordField()
    let second = sameEditor ? Self.discordField(focus: first.focusToken, draft: "oops") : Self.discordField()
    let editor = TestComposer()
    let c = AutospeakCoordinator(config: AutospeakConfig(debounceSeconds: 0), backend: MockSuggestionBackend(),
                                 capturer: editor, inserter: editor)
    await c.handleFocusUpdate(first)
    await c.pollCaptureIfNeeded()
    let token = try XCTUnwrap(c.activeDisplayedToken)
    let delivered = XCTestExpectation(description: "Waiting for the original Tab approval")
    let finish = AsyncStream<Void>.makeStream()
    defer { finish.continuation.finish() }
    let state = TapState { delivery in
      XCTAssertEqual(delivery.expectedToken, token)
      editor.accepted = delivery.acceptedKey
      delivered.fulfill()
      // Keep the delivery alive so cancellation cannot mask a stale approval.
      for await _ in finish.stream {}
    }
    func render() {
      state.updateFixture(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
                   activeWorkspacePID: 47, frontmostBundle: first.bundleIdentifier)
    }
    render()
    async let tab = Self.tab(state, target: 47)
    let result = await XCTWaiter.fulfillment(of: [delivered], timeout: 1)
    XCTAssertEqual(result, .completed)
    let gate = try XCTUnwrap(editor.accepted)
    if transition {
      state.updateFixture(c, enabled: false, ghostRendered: false, isGhostTruncated: false,
                   activeWorkspacePID: 47, frontmostBundle: first.bundleIdentifier, transitioningTo: second)
    }
    await c.handleFocusUpdate(second)
    XCTAssertTrue(c.usesEditorInput)
    XCTAssertEqual(c.activeSnapshot?.focusToken, second.focusToken)
    XCTAssertEqual(c.activeSnapshot?.draft, second.draft)
    XCTAssertNotEqual(c.currentGenerationID, token.generationID)
    render()
    XCTAssertTrue(gate.authorize(token.text, processID: first.processID))
    let output = await tab
    XCTAssertNil(output)
    XCTAssertTrue(gate.wasRejected)
    XCTAssertFalse(gate.wasApplied)
    // A rejected down was consumed. In its own editor its matching repeat
    // and release must still be swallowed without ever rewriting the key.
    XCTAssertEqual(try Self.key(state, 48, repeated: true), sameEditor ? nil : 48)
    XCTAssertEqual(try Self.key(state, 48, .keyUp), sameEditor ? nil : 48)
  }

  @MainActor func testEditedSnapshotKeepsTheRewrittenTabUntilRelease() async throws {
    for releaseDuringUpdate in [true, false] {
      let field = Self.discordField()
      let editor = TestComposer()
      let c = AutospeakCoordinator(config: AutospeakConfig(debounceSeconds: 0), backend: MockSuggestionBackend(),
                                   capturer: editor, inserter: editor)
      c.focusRevalidator = { field }
      await c.handleFocusUpdate(field)
      await c.pollCaptureIfNeeded()
      let token = try XCTUnwrap(c.activeDisplayedToken)
      let state = TapState { delivery in
        editor.accepted = delivery.acceptedKey
        await c.handleKeyEvent(delivery.event, expectedToken: delivery.expectedToken,
                               expectedDetailsSession: delivery.expectedDetailsSession, via: editor)
      }
      func render(enabled: Bool, pending: FocusedComposerSnapshot? = nil) {
        state.updateFixture(c, enabled: enabled, ghostRendered: enabled, isGhostTruncated: false,
                     activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier, transitioningTo: pending)
      }
      render(enabled: true)
      let down = await Self.tab(state, target: 47)
      XCTAssertEqual(down?.code, 0)
      XCTAssertEqual(down?.text, token.text)
      let edited = Self.discordField(focus: field.focusToken, draft: token.text)
      render(enabled: false, pending: edited)
      // A queued render can run before the coordinator receives the edit.
      render(enabled: false)
      XCTAssertNil(try Self.key(state, 48, repeated: true))
      XCTAssertEqual(try Self.key(state, 15, flags: .maskAlternate), 15)
      XCTAssertEqual(try Self.key(state, 15, .keyUp), 15)
      for code: CGKeyCode in [51, 117, 53] {
        XCTAssertEqual(try Self.key(state, code), Int64(code))
        XCTAssertEqual(try Self.key(state, code, .keyUp), Int64(code))
      }
      if !releaseDuringUpdate {
        await c.handleFocusUpdate(edited)
        render(enabled: true)
        XCTAssertNil(try Self.key(state, 48, repeated: true))
        XCTAssertEqual(try Self.key(state, 48, flags: .maskShift, repeated: true), 48)
        XCTAssertEqual(try Self.key(state, 48, repeated: true), 48)
      }
      XCTAssertEqual(try Self.key(state, 48, .keyUp, pid: 0), 0)
      XCTAssertEqual(try Self.key(state, 48, .keyUp), 48)
    }
  }

  @MainActor func testSnapshotTransitionStopsHoldingShortcutsOnSwitchOrInterruption() async throws {
    let (c, _, field) = try await Self.nativeComposer()
    let state = TapState { _ in }
    func render(_ pending: FocusedComposerSnapshot? = nil) {
      state.updateFixture(c, enabled: pending == nil, ghostRendered: false, isGhostTruncated: false,
                   activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier, transitioningTo: pending)
    }
    for interruption: CGEventType? in [nil, .tapDisabledByTimeout, .tapDisabledByUserInput] {
      render()
      XCTAssertNil(try Self.key(state, 15, flags: .maskAlternate))
      render(field)
      XCTAssertNil(try Self.key(state, 15, flags: .maskAlternate, repeated: true))
      if let interruption {
        _ = try Self.key(state, 15, interruption)
      } else {
        let (_, _, anotherChat) = try await Self.nativeComposer()
        render(anotherChat)
      }
      XCTAssertEqual(try Self.key(state, 15, flags: .maskAlternate, repeated: true), 15)
      XCTAssertEqual(try Self.key(state, 15, .keyUp), 15)
    }
    render()
    XCTAssertNil(try Self.key(state, 15, flags: .maskAlternate))
    render(field)
    XCTAssertEqual(try Self.key(state, 58, .flagsChanged), 58)
    XCTAssertEqual(try Self.key(state, 58, .flagsChanged, flags: .maskAlternate), 58)
    XCTAssertEqual(try Self.key(state, 15, flags: .maskAlternate, repeated: true), 15)
    XCTAssertEqual(try Self.key(state, 15, .keyUp), 15)
  }

  @MainActor func testScreenshotSelectionPassesThroughAndKeepsOnlyTheVerifiedReply() async throws {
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
      await c.handleKeyEvent(delivery.event, expectedToken: delivery.expectedToken,
                             expectedDetailsSession: delivery.expectedDetailsSession, via: editor)
    }
    state.updateFixture(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
                 activeWorkspacePID: 47, frontmostBundle: field.bundleIdentifier)
    func pass(_ event: CGEvent, target: Int64) {
      event.setIntegerValueField(.eventTargetUnixProcessID, value: target)
      let flags = event.flags
      let code = event.getIntegerValueField(.keyboardEventKeycode)
      let result = processKeyboardEvent(event.type, event, state: state, isSecureInputEnabled: { false })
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
        state.updateFixture(c, enabled: enabled, ghostRendered: true, isGhostTruncated: false,
                     activeWorkspacePID: 47, frontmostBundle: id)
      }
      func pass(_ type: CGEventType) throws {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        event.flags = []
        event.setIntegerValueField(.eventTargetUnixProcessID, value: 47)
        let result = processKeyboardEvent(type, event, state: state, isSecureInputEnabled: { false })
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
                                 expectedDetailsSession: delivery.expectedDetailsSession,
                                 isGhostTruncated: delivery.isGhostTruncated, via: editor)
        }
        state.updateFixture(c, enabled: true, ghostRendered: true, isGhostTruncated: false,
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
        XCTAssertNil(try Self.key(state, 48, repeated: true))
        if role == "AXTextArea", draft != nil {
          XCTAssertEqual(try Self.key(state, 48, flags: .maskShift, repeated: true), 48)
        }
        let released = try Self.key(state, 48, .keyUp)
        if role == "AXTextArea" {
          XCTAssertEqual(released, 0)
        } else {
          XCTAssertNil(released)
        }
        let duplicate = await Self.tab(state, target: 47)
        XCTAssertEqual(duplicate?.code, 48)
        XCTAssertEqual(try Self.key(state, 48, .keyUp), 48)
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

  func testWebEditorChecksTheNumberFromTheSameLayoutAsTheTap() throws {
    let layout = ShortcutLayout { code in code == 26 ? "3" : (code == 20 ? "#" : nil) }
    for (code, shouldEdit): (CGKeyCode, Bool) in [(26, true), (20, false), (48, true)] {
      let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
      key.flags = []
      let approval = AcceptedKeyText(processID: 47, layout: layout)
      XCTAssertTrue(approval.authorize("a short reply", processID: 47))
      XCTAssertEqual(approval.applyIfApproved(to: key, stillCurrent: { true }), shouldEdit)
      XCTAssertEqual(key.getIntegerValueField(.keyboardEventKeycode), shouldEdit ? 0 : Int64(code))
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
    for flags: CGEventFlags in [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn] {
      tab.flags = flags
      XCTAssertFalse(AcceptedKeyText.apply("test", to: tab))
    }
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

  @MainActor func testLiveCallbackPassesBackspaceThroughAnUnarmedTap() async {
    let state = TapState { _ in XCTFail("An unarmed tap must not deliver an edit") }
    let passed = await Task.detached {
      guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 51, keyDown: true),
            let proxy = OpaquePointer(bitPattern: 1) else { return false }
      let callback: CGEventTapCallBack = handleKeyboardEvent
      let context = Unmanaged.passUnretained(state).toOpaque()
      return withExtendedLifetime(state) {
        callback(proxy, .keyDown, event, context)?.takeUnretainedValue() === event &&
          event.getIntegerValueField(.keyboardEventKeycode) == 51
      }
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
