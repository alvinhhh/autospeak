import AppKit
import AutospeakCore
import Carbon
import os

struct InterceptedKeyDelivery: Sendable {
  let event: KeyboardStateMachine.KeyEvent
  let expectedToken: DisplayedSuggestionToken?
  let isGhostTruncated: Bool
  let acceptedKey: AcceptedKeyText?
  var sendOrigin: AutospeakCoordinator.SendOrigin?
}

private struct LockedTapSnapshot: Sendable {
  var machine = KeyboardStateMachine()
  var expectedPID: Int32 = 0
  var frontmostPID: Int32 = 0
  var expectedBundle: String?
  var draftOrigin: AutospeakCoordinator.SendOrigin?
  var isBusy = false
  var usesEditorInput = false
  var pointerCheck: (id: UUID, deadline: ContinuousClock.Instant)?
  /// All valid suggestion tokens for the current generation, indexed identically to `machine.suggestions`.
  var tokens: [DisplayedSuggestionToken] = []
}

/// AX queries and rendering may block the main run loop. Ordinary keystrokes must
/// return to the target without waiting for either one.
private final class TapThread: @unchecked Sendable {
  let port: CFMachPort
  let source: CFRunLoopSource
  private let runLoop = OSAllocatedUnfairLock<CFRunLoop?>(uncheckedState: nil)

  init(_ port: CFMachPort) {
    self.port = port
    source = CFMachPortCreateRunLoopSource(nil, port, 0)
  }

  func run(keepingAlive state: TapState) {
    Thread.detachNewThread { [self, state] in
      Thread.current.name = "Autospeak keyboard"
      Thread.current.qualityOfService = .userInteractive
      let loop = CFRunLoopGetCurrent()!
      runLoop.withLockUnchecked { $0 = loop }
      defer { runLoop.withLockUnchecked { $0 = nil } }
      guard CFMachPortIsValid(port) else { return }
      CFRunLoopAddSource(loop, source, .commonModes)
      CGEvent.tapEnable(tap: port, enable: true)
      withExtendedLifetime(state) {
        while CFMachPortIsValid(port) {
          CFRunLoopRunInMode(.defaultMode, 10, false)
        }
      }
    }
  }

  func stop() {
    CFMachPortInvalidate(port)
    CFRunLoopSourceInvalidate(source)
    runLoop.withLockUnchecked { if let loop = $0 { CFRunLoopStop(loop) } }
  }
}

final class TapState: Sendable {
  fileprivate let locked = OSAllocatedUnfairLock(initialState: LockedTapSnapshot())
  let deliver: @MainActor @Sendable (InterceptedKeyDelivery) async -> Void
  fileprivate let driver = OSAllocatedUnfairLock<TapThread?>(initialState: nil)

  init(_ deliver: @escaping @MainActor @Sendable (InterceptedKeyDelivery) async -> Void) {
    self.deliver = deliver
  }

  @MainActor func update(_ c: AutospeakCoordinator, enabled: Bool, ghostRendered: Bool, isGhostTruncated: Bool,
                         activeWorkspacePID: Int32, frontmostBundle: String?) {
    let tokens = enabled ? c.currentDisplayedTokens : []
    var m = KeyboardStateMachine()
    m.isAllowedContext = enabled && c.activeApp != nil && c.activeSnapshot?.hasKeyboardFocus == true && !IsSecureEventInputEnabled()
    m.canInsertInline = c.activeSnapshot?.canSuggestInline == true
    m.isGhostVisible = enabled && ghostRendered && c.isGhostVisible && !tokens.isEmpty
    m.isGhostTruncated = isGhostTruncated
    m.isDetailsOpen = c.isDetailsOpen
    m.suggestions = tokens.map(\.text)
    m.selectedSuggestionIndex = c.selectedSuggestionIndex
    let machine = m
    let pid = enabled ? (c.activeSnapshot?.processID ?? 0) : 0
    let expectedBundle = c.activeSnapshot?.bundleIdentifier
    let isBusy = c.isBusy || c.awaitingDebounce
    let draftOrigin = c.draftOrigin
    let usesEditorInput = c.usesEditorInput
    locked.withLock { snap in
      if !enabled || pid != snap.expectedPID { snap.pointerCheck = nil }
      snap.machine = machine
      snap.expectedPID = pid
      snap.expectedBundle = expectedBundle
      snap.draftOrigin = draftOrigin
      snap.isBusy = isBusy
      snap.usesEditorInput = usesEditorInput
      snap.frontmostPID = activeWorkspacePID == -1 && frontmostBundle == expectedBundle ? pid : activeWorkspacePID
      snap.tokens = tokens
    }
  }

  // A wheel gesture can generate dozens of events. Keep the panel in place,
  // disarm acceptance immediately, then check the editor once the host has
  // handled the last event. Never do AX work or wait on the event tap.
  fileprivate func pointerEvent(_ key: KeyboardStateMachine.KeyEvent, target: Int64) {
    let ticket = locked.withLock { snap -> UUID? in
      guard snap.machine.isAllowedContext, snap.expectedPID > 0,
            target == Int64(snap.expectedPID), snap.frontmostPID == snap.expectedPID,
            !snap.machine.isDetailsOpen, snap.machine.isGhostVisible || snap.isBusy else { return nil }
      let deadline = ContinuousClock.now.advanced(by: .milliseconds(key == .mouseClick ? 24 : 60))
      if snap.pointerCheck != nil {
        snap.pointerCheck?.deadline = deadline
        return nil
      }
      let id = UUID()
      snap.pointerCheck = (id, deadline)
      return id
    }
    guard let ticket else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      while let check = locked.withLock({ $0.pointerCheck }), check.id == ticket {
        if check.deadline > .now {
          try? await Task.sleep(until: check.deadline, clock: .continuous)
          continue
        }
        await deliver(.init(event: key, expectedToken: nil, isGhostTruncated: false, acceptedKey: nil))
        let done = locked.withLock { snap in
          guard snap.pointerCheck?.id == ticket else { return true }
          guard snap.pointerCheck?.deadline == check.deadline else { return false }
          snap.pointerCheck = nil
          return true
        }
        if done { return }
      }
    }
  }

  func stop() {
    let thread = driver.withLock { current in
      defer { current = nil }
      return current
    }
    locked.withLock { $0 = LockedTapSnapshot() }
    thread?.stop()
  }

  deinit { stop() }
}

@MainActor final class KeyboardInterceptor {
  private let state: TapState
  private var workspaceObserver: NSObjectProtocol?

  init(_ deliver: @escaping @MainActor @Sendable (InterceptedKeyDelivery) async -> Void) {
    state = TapState(deliver)
    let initialPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    state.locked.withLock { $0.frontmostPID = initialPID }
    workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak state] note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      let pid = app?.processIdentifier ?? 0
      let id = app?.bundleIdentifier
      state?.locked.withLock { snapshot in
        snapshot.frontmostPID = pid == -1 && id == snapshot.expectedBundle ? snapshot.expectedPID : pid
        if snapshot.frontmostPID != snapshot.expectedPID { snapshot.machine.isAllowedContext = false }
      }
    }
  }

  func update(_ c: AutospeakCoordinator, enabled: Bool, ghostRendered: Bool, isGhostTruncated: Bool) {
    let frontmost = NSWorkspace.shared.frontmostApplication
    state.update(c, enabled: enabled, ghostRendered: ghostRendered, isGhostTruncated: isGhostTruncated,
                 activeWorkspacePID: frontmost?.processIdentifier ?? 0, frontmostBundle: frontmost?.bundleIdentifier)
  }

  func canHandleShortcuts(for snapshot: FocusedComposerSnapshot) -> Bool {
    guard snapshot.hasKeyboardFocus, !IsSecureEventInputEnabled(),
          let thread = state.driver.withLock({ $0 }),
          let front = NSWorkspace.shared.frontmostApplication,
          AccessibilityTracker.matchesFocusedProcess(
            workspacePID: front.processIdentifier, focusedPID: snapshot.processID,
            bundleID: snapshot.bundleIdentifier, focusedBundleID: front.bundleIdentifier) else { return false }
    return CFMachPortIsValid(thread.port) && CGEvent.tapIsEnabled(tap: thread.port)
  }

  func start() {
    guard state.driver.withLock({ $0 == nil }) else { return }
    let mask = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel].reduce(
      UInt64(0)
    ) { $0 | (1 << $1.rawValue) }
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask,
        callback: handleKeyboardEvent, userInfo: Unmanaged.passUnretained(state).toOpaque())
    else {
      RuntimeDiagnostics.record("Keyboard", "Keyboard tap unavailable. Check Device Control and reopen Autospeak.", issue: true)
      return
    }
    let thread = TapThread(port)
    state.driver.withLock { $0 = thread }
    thread.run(keepingAlive: state)
    RuntimeDiagnostics.record("Keyboard", "Keyboard tap enabled")
  }

  func stop() {
    state.stop()
  }

  func shutdown() {
    if let workspaceObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
      self.workspaceObserver = nil
    }
    state.stop()
  }

  deinit { state.stop() }
}

// A standalone callback must not inherit the main actor of start(). The system
// calls it on the tap's event loop, even for keys unrelated to Autospeak.
func handleKeyboardEvent(
  _ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
  _ context: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
  let original = Unmanaged.passUnretained(event)
  guard let context else { return original }
  let state = Unmanaged<TapState>.fromOpaque(context).takeUnretainedValue()
  if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
    if let thread = state.driver.withLock({ $0 }) {
      CGEvent.tapEnable(tap: thread.port, enable: true)
      RuntimeDiagnostics.record("Keyboard", "Keyboard tap re-enabled")
    }
    return original
  }
  if IsSecureEventInputEnabled() { return original }

  let target = event.getIntegerValueField(.eventTargetUnixProcessID)
  let key = keyboardAction(for: event, type: type)
  // Leave the rendered reply and its acceptance token intact. The screenshot
  // shortcut needs no focus query, model request or work on the main thread.
  if key.isScreenshotShortcut { return original }
  if key == .mouseClick || key == .scrollOrWindowMoved {
    state.pointerEvent(key, target: target)
    return original
  }
  let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

  struct Decision {
    let action: KeyboardStateMachine.KeyAction
    let truncated: Bool
    var token: DisplayedSuggestionToken?
    var editorPID: Int32?
    var sendOrigin: AutospeakCoordinator.SendOrigin?
    var ignoreRepeat = false
  }
  // Never call NSRunningApplication or AX inside the event tap.
  let outcome: Decision? =
    state.locked.withLock { snap in
      guard snap.machine.isAllowedContext, snap.expectedPID > 0 else { return nil }
      if snap.pointerCheck != nil, case .tab = key { return nil }
      let isFrontmost = snap.frontmostPID == snap.expectedPID
      guard isFrontmost, KeyboardStateMachine.matchesDestination(
        target: target,
        expected: snap.expectedPID,
        active: target == 0 && type == .keyDown && isFrontmost
      ) else { return nil }
      let truncatedBefore = snap.machine.isGhostTruncated
      let sendOrigin = key == .returnOrEnter && !isRepeat ? snap.draftOrigin : nil
      let hadActiveWork = snap.machine.isGhostVisible || snap.isBusy
      if isRepeat {
        // Match without changing the selected row. A held refresh key must
        // neither spend another request nor type an Option character.
        var probe = snap.machine
        switch probe.handle(key) {
        case .consumeAndAcceptSuggestion, .consumeAndPreviewTruncated, .consumeAndCycleSuggestion,
             .consumeAndToggleDetails, .consumeAndRefresh:
          return Decision(action: .passThrough, truncated: false, ignoreRepeat: true)
        case .passThrough, .dismissGhostAndPassThrough: break
        }
      }
      let action = snap.machine.handle(key)
      switch action {
      case .consumeAndAcceptSuggestion(let index, let text):
        guard snap.tokens.indices.contains(index), snap.tokens[index].text == text else {
          return nil
        }
        let matchedToken = snap.tokens[index]
        snap.tokens = []
        return Decision(action: action, truncated: truncatedBefore, token: matchedToken,
                        editorPID: snap.usesEditorInput ? snap.expectedPID : nil)
      case .consumeAndPreviewTruncated(let index, let text):
        guard snap.tokens.indices.contains(index), snap.tokens[index].text == text else {
          return nil
        }
        let token = snap.tokens[index]
        snap.tokens = []
        return Decision(action: action, truncated: truncatedBefore, token: token)
      case .consumeAndCycleSuggestion(let index, _):
        guard snap.tokens.indices.contains(index) else { return nil }
        let token = snap.tokens[index]
        snap.tokens = []
        snap.machine.isGhostVisible = false
        return Decision(action: action, truncated: true, token: token)
      case .consumeAndToggleDetails, .consumeAndRefresh:
        return Decision(action: action, truncated: truncatedBefore, sendOrigin: sendOrigin)
      case .dismissGhostAndPassThrough:
        snap.tokens = []
        return Decision(action: action, truncated: truncatedBefore, sendOrigin: sendOrigin)
      case .passThrough:
        // Observe a possible send even when draft completions are disabled.
        // Return still goes straight through to the host application.
        guard hadActiveWork || sendOrigin != nil else { return nil }
        return Decision(action: action, truncated: truncatedBefore, sendOrigin: sendOrigin)
      }
    }

  guard let outcome else { return original }
  if outcome.ignoreRepeat { return nil }
  let acceptedKey = outcome.editorPID.map { AcceptedKeyText(processID: $0) }
  let delivery = InterceptedKeyDelivery(
    event: key,
    expectedToken: outcome.token,
    isGhostTruncated: outcome.truncated,
    acceptedKey: acceptedKey,
    sendOrigin: outcome.sendOrigin
  )
  Task { @MainActor in
    defer { delivery.acceptedKey?.cancel() }
    await state.deliver(delivery)
  }
  if let acceptedKey {
    let applied = acceptedKey.applyIfApproved(to: event) {
      !IsSecureEventInputEnabled() && state.locked.withLock { snapshot in
        snapshot.machine.isAllowedContext && snapshot.pointerCheck == nil && snapshot.usesEditorInput &&
          snapshot.expectedPID == acceptedKey.processID && snapshot.frontmostPID == acceptedKey.processID
      }
    }
    guard applied else {
      RuntimeDiagnostics.record("Shortcut", "Edit expired or focus changed before insertion")
      return nil
    }
    return original
  }
  switch outcome.action {
  case .consumeAndAcceptSuggestion, .consumeAndPreviewTruncated, .consumeAndCycleSuggestion,
    .consumeAndToggleDetails, .consumeAndRefresh:
    RuntimeDiagnostics.record("Shortcut", "Verified shortcut intercepted")
    return nil
  default:
    return original
  }
}

func keyboardAction(for event: CGEvent, type: CGEventType) -> KeyboardStateMachine.KeyEvent {
  let key: KeyboardStateMachine.KeyEvent
  if type == .scrollWheel {
    key = .scrollOrWindowMoved
  } else if type != .keyDown {
    key = .mouseClick
  } else {
    var mods: KeyboardStateMachine.KeyModifiers = []
    if event.flags.contains(.maskAlternate) { mods.insert(.option) }
    if event.flags.contains(.maskCommand) { mods.insert(.command) }
    if event.flags.contains(.maskControl) { mods.insert(.control) }
    if event.flags.contains(.maskShift) { mods.insert(.shift) }
    switch event.getIntegerValueField(.keyboardEventKeycode) {
    case 48: key = .tab(modifiers: mods)
    case 2: key = .keyD(modifiers: mods)
    case 15: key = .keyR(modifiers: mods)
    case 18...21:
      key = .numberKey(
        Int(event.getIntegerValueField(.keyboardEventKeycode)) - 17, modifiers: mods)
    case 23: key = .numberKey(5, modifiers: mods)
    case 53: key = .escape
    case 36, 76: key = mods.isEmpty ? .returnOrEnter : .otherPrintableOrEditingKey
    default: key = .otherPrintableOrEditingKey
    }
  }
  return key
}
