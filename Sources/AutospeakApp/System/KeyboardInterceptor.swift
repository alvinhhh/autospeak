import AppKit
import AutospeakCore
import Carbon
import os

struct InterceptedKeyDelivery: Sendable {
  let event: KeyboardStateMachine.KeyEvent
  let expectedToken: DisplayedSuggestionToken?
  let expectedDetailsSession: AutospeakCoordinator.DetailsSession?
  let isGhostTruncated: Bool
  let acceptedKey: AcceptedKeyText?
  var sendOrigin: AutospeakCoordinator.SendOrigin?
}

private struct LockedTapSnapshot: Sendable {
  struct HeldShortcut: Sendable {
    // The dictionary key and modifiers identify a press even if the layout changes.
    var suppressedModifiers: KeyboardStateMachine.KeyModifiers?
    // An approved editor edit rewrites the down. Its release must match.
    var replacementCode: Int64?
  }

  var machine = KeyboardStateMachine()
  var layout: ShortcutLayout = .unavailable
  weak var coordinator: AutospeakCoordinator?
  var expectedPID: Int32 = 0
  var focusToken: UUID?
  var detailsSession: AutospeakCoordinator.DetailsSession?
  var awaitingSnapshot = false
  var frontmostPID: Int32 = 0
  var expectedBundle: String?
  var draftOrigin: AutospeakCoordinator.SendOrigin?
  var isBusy = false
  var usesEditorInput = false
  var heldShortcuts: [Int64: HeldShortcut] = [:]
  // A held key can outlive both permission to write and the editor's readback.
  var approval: (key: AcceptedKeyText, generation: UInt64)?
  var readback: AcceptedKeyText?
  var pendingDismissal: UUID?
  var pointerCheck: (id: UUID, deadline: ContinuousClock.Instant)?
  /// All valid suggestion tokens for the current generation, indexed identically to `machine.suggestions`.
  var tokens: [DisplayedSuggestionToken] = []

  func matchesDestination(target: Int64) -> Bool {
    frontmostPID == expectedPID &&
      KeyboardStateMachine.matchesDestination(target: target, expected: expectedPID, active: true)
  }

  mutating func disarmReplies() {
    machine.isGhostVisible = false
    machine.isDetailsOpen = false
    tokens = []
  }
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

  init(layout: ShortcutLayout = .us, _ deliver: @escaping @MainActor @Sendable (InterceptedKeyDelivery) async -> Void) {
    self.deliver = deliver
    locked.withLock { $0.layout = layout }
  }

  @MainActor func setLayout(_ layout: ShortcutLayout) {
    locked.withLock { $0.layout = layout }
  }

  @MainActor func update(_ c: AutospeakCoordinator, enabled: Bool, ghostRendered: Bool, isGhostTruncated: Bool,
                         activeWorkspacePID: Int32, frontmostBundle: String?,
                         transitioningTo pending: FocusedComposerSnapshot? = nil) {
    update(c, enabled: enabled, ghostRendered: ghostRendered, isGhostTruncated: isGhostTruncated,
           activeWorkspacePID: activeWorkspacePID, frontmostBundle: frontmostBundle, transitioningTo: pending,
           isSecureInputEnabled: IsSecureEventInputEnabled)
  }

  @MainActor func update(_ c: AutospeakCoordinator, enabled: Bool, ghostRendered: Bool, isGhostTruncated: Bool,
                         activeWorkspacePID: Int32, frontmostBundle: String?,
                         transitioningTo pending: FocusedComposerSnapshot? = nil,
                         isSecureInputEnabled: () -> Bool) {
    let field = pending ?? c.activeSnapshot
    let focused = c.config.isEnabled && c.activeApp != nil && field?.hasKeyboardFocus == true &&
      field?.isSecureField == false && field?.isPrivateWindow == false && !isSecureInputEnabled()
    let armed = enabled && pending == nil && focused
    let tokens = armed ? c.currentDisplayedTokens : []
    var m = KeyboardStateMachine()
    m.isAllowedContext = armed
    m.canInsertInline = c.activeSnapshot?.canSuggestInline == true
    m.isGhostVisible = armed && ghostRendered && c.isGhostVisible && !tokens.isEmpty
    m.isGhostTruncated = isGhostTruncated
    let detailsSession = c.detailsSession
    m.isDetailsOpen = detailsSession.isOpen
    m.suggestions = tokens.map(\.text)
    m.selectedSuggestionIndex = c.selectedSuggestionIndex
    let machine = m
    let pid = field?.processID ?? 0
    let expectedBundle = field?.bundleIdentifier
    // Keep forwarding edits while a completed reply waits for the page.
    // Only rendered display tokens can arm Tab.
    let isBusy = c.isBusy || c.awaitingDebounce || c.awaitingReplyVerification
    let draftOrigin = c.draftOrigin
    let usesEditorInput = c.usesEditorInput
    let generation = c.currentGenerationID
    locked.withLock { snap in
      let sameEditor = pid == snap.expectedPID && field?.focusToken == snap.focusToken
      if !armed || !sameEditor { snap.pointerCheck = nil }
      let frontmostPID = activeWorkspacePID == -1 && frontmostBundle == expectedBundle ? pid : activeWorkspacePID
      // A queued render can also arrive disabled while the coordinator catches
      // up. Keep only the keys already held in this exact editor.
      let keepHeld = focused && sameEditor && frontmostPID == pid && (armed || pending != nil || snap.awaitingSnapshot)
      snap.awaitingSnapshot = !armed && keepHeld
      if !keepHeld { snap.heldShortcuts.removeAll() }
      if !keepHeld || !armed || snap.approval?.generation != generation || snap.detailsSession != detailsSession {
        snap.approval = nil
      }
      if !sameEditor || !focused {
        snap.readback = nil
        snap.pendingDismissal = nil
      }
      snap.machine = machine
      snap.coordinator = c
      snap.expectedPID = pid
      snap.focusToken = field?.focusToken
      snap.detailsSession = detailsSession
      snap.expectedBundle = expectedBundle
      snap.draftOrigin = draftOrigin
      snap.isBusy = isBusy
      snap.usesEditorInput = usesEditorInput
      snap.frontmostPID = frontmostPID
      snap.tokens = tokens
      // A render queued before a host edit must not make the old rows usable
      // again while the dismissal is still waiting for the main actor.
      if snap.pendingDismissal != nil { snap.disarmReplies() }
    }
  }

  @MainActor fileprivate func deliverKey(_ delivery: InterceptedKeyDelivery, focus: UUID, dismissal: UUID?) async {
    defer {
      delivery.acceptedKey?.cancel()
      locked.withLock { snap in
        if let key = delivery.acceptedKey {
          if snap.approval?.key === key { snap.approval = nil }
          if snap.readback === key { snap.readback = nil }
        }
        if let dismissal, snap.pendingDismissal == dismissal { snap.pendingDismissal = nil }
      }
    }
    // The tracker and coordinator can change editors on separate turns.
    // Both must still identify the editor that received this key.
    let coordinator = locked.withLock { $0.focusToken == focus ? $0.coordinator : nil }
    guard coordinator?.activeSnapshot?.focusToken == focus else { return }
    if let session = delivery.expectedDetailsSession, coordinator?.detailsSession != session {
      // Only the coordinator can tell whether a following edit reused a
      // draft ending that Escape dismissed in this same field.
      guard delivery.event == .escape, !session.isOpen, coordinator?.isDetailsOpen == false else { return }
    }
    await deliver(delivery)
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
        await deliver(.init(event: key, expectedToken: nil, expectedDetailsSession: nil,
                            isGhostTruncated: false, acceptedKey: nil))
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

private final class LayoutObservation {
  private let token: NSObjectProtocol

  @MainActor init(state: TapState) {
    token = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
      object: nil, queue: .main
    ) { [weak state] _ in
      guard let state else { return }
      MainActor.assumeIsolated { state.setLayout(.current()) }
    }
    state.setLayout(.current())
  }

  deinit { DistributedNotificationCenter.default().removeObserver(token) }
}

@MainActor final class KeyboardInterceptor {
  private let state: TapState
  private var workspaceObserver: NSObjectProtocol?
  private var layoutObserver: LayoutObservation?

  init(_ deliver: @escaping @MainActor @Sendable (InterceptedKeyDelivery) async -> Void) {
    state = TapState(layout: .unavailable, deliver)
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
        if snapshot.frontmostPID != snapshot.expectedPID {
          snapshot.machine.isAllowedContext = false
          snapshot.heldShortcuts.removeAll()
        }
      }
    }
  }

  func update(_ c: AutospeakCoordinator, enabled: Bool, ghostRendered: Bool, isGhostTruncated: Bool,
              transitioningTo pending: FocusedComposerSnapshot? = nil) {
    let frontmost = NSWorkspace.shared.frontmostApplication
    state.update(c, enabled: enabled, ghostRendered: ghostRendered, isGhostTruncated: isGhostTruncated,
                 activeWorkspacePID: frontmost?.processIdentifier ?? 0, frontmostBundle: frontmost?.bundleIdentifier,
                 transitioningTo: pending)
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
    let mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .scrollWheel].reduce(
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
    layoutObserver = LayoutObservation(state: state)
    let thread = TapThread(port)
    state.driver.withLock { $0 = thread }
    thread.run(keepingAlive: state)
    RuntimeDiagnostics.record("Keyboard", "Keyboard tap enabled")
  }

  func stop() {
    layoutObserver = nil
    state.stop()
  }

  func shutdown() {
    if let workspaceObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
      self.workspaceObserver = nil
    }
    stop()
  }

  deinit { state.stop() }
}

// A standalone callback must not inherit the main actor of start(). The system
// calls it on the tap's event loop, even for keys unrelated to Autospeak.
func handleKeyboardEvent(
  _ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
  _ context: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
  guard let context else { return Unmanaged.passUnretained(event) }
  let state = Unmanaged<TapState>.fromOpaque(context).takeUnretainedValue()
  // Query the system separately at entry and immediately before an approved edit.
  return processKeyboardEvent(type, event, state: state, isSecureInputEnabled: IsSecureEventInputEnabled)
}

func processKeyboardEvent(
  _ type: CGEventType, _ event: CGEvent, state: TapState, isSecureInputEnabled: () -> Bool
) -> Unmanaged<CGEvent>? {
  let original = Unmanaged.passUnretained(event)
  if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
    // A release may have gone by while the tap was unavailable.
    state.locked.withLock { $0.heldShortcuts.removeAll() }
    if let thread = state.driver.withLock({ $0 }) {
      CGEvent.tapEnable(tap: thread.port, enable: true)
      RuntimeDiagnostics.record("Keyboard", "Keyboard tap re-enabled")
    }
    return original
  }
  if isSecureInputEnabled() {
    state.locked.withLock { $0.heldShortcuts.removeAll() }
    return original
  }

  let target = event.getIntegerValueField(.eventTargetUnixProcessID)
  if type == .flagsChanged {
    // A modifier can change and change back before the next repeat. Stop
    // suppressing repeats, but still pair the release with its original down.
    let mods = keyModifiers(event.flags)
    state.locked.withLock { snap in
      for (code, held) in snap.heldShortcuts where held.suppressedModifiers != mods {
        snap.heldShortcuts[code]?.suppressedModifiers = nil
      }
    }
    return original
  }
  if type == .keyUp {
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    let held = state.locked.withLock { snap -> LockedTapSnapshot.HeldShortcut? in
      let press = snap.heldShortcuts.removeValue(forKey: code)
      return snap.matchesDestination(target: target) ? press : nil
    }
    guard let held else { return original }
    guard let replacement = held.replacementCode else { return nil }
    event.setIntegerValueField(.keyboardEventKeycode, value: replacement)
    var empty: UniChar = 0
    event.keyboardSetUnicodeString(stringLength: 0, unicodeString: &empty)
    return original
  }
  guard type == .keyDown else {
    state.pointerEvent(type == .scrollWheel ? .scrollOrWindowMoved : .mouseClick, target: target)
    return original
  }
  let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
  let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
  let mods = keyModifiers(event.flags)

  struct Decision {
    let action: KeyboardStateMachine.KeyAction
    let input: KeyboardStateMachine.KeyEvent
    let focus: UUID
    var truncated: Bool
    var token: DisplayedSuggestionToken?
    var detailsSession: AutospeakCoordinator.DetailsSession?
    var acceptedKey: AcceptedKeyText?
    var dismissal: UUID?
    var sendOrigin: AutospeakCoordinator.SendOrigin?
    var ignoreRepeat = false
  }
  // Never call NSRunningApplication or AX inside the event tap.
  let outcome: Decision? =
    state.locked.withLock { snap in
      guard snap.matchesDestination(target: target), let focus = snap.focusToken else {
        snap.heldShortcuts[keyCode] = nil
        return nil
      }
      // Only suppress the exact chord we intercepted, even across renders.
      // A new down repairs a missed up. Releasing Option lets D/R type again.
      if isRepeat, snap.heldShortcuts[keyCode]?.suppressedModifiers == mods {
        return Decision(action: .passThrough, input: .otherPrintableOrEditingKey, focus: focus,
                        truncated: false, ignoreRepeat: true)
      }
      // Resume native repeats, but still release a rewritten editor down.
      if isRepeat, snap.heldShortcuts[keyCode]?.replacementCode != nil {
        snap.heldShortcuts[keyCode]?.suppressedModifiers = nil
      } else {
        snap.heldShortcuts[keyCode] = nil
      }
      let key = keyDownAction(keyCode, modifiers: mods, layout: snap.layout)
      guard !key.isScreenshotShortcut,
            snap.machine.isAllowedContext || (snap.awaitingSnapshot && snap.readback != nil) else { return nil }
      if snap.pointerCheck != nil, case .tab = key { return nil }
      // A native repeat can invalidate a reply, but must never trigger a shortcut
      // or a second send when the coordinator rechecks the event asynchronously.
      let input: KeyboardStateMachine.KeyEvent = isRepeat ? .otherPrintableOrEditingKey : key
      let truncatedBefore = snap.machine.isGhostTruncated
      let sendOrigin = input == .returnOrEnter ? snap.draftOrigin : nil
      let hadActiveWork = snap.machine.isGhostVisible || snap.isBusy || snap.readback != nil
      let action = snap.machine.handle(input)
      var decision = Decision(action: action, input: input, focus: focus,
                              truncated: truncatedBefore, sendOrigin: sendOrigin)
      // The machine can disarm rows during handle(). Keep the rendered session,
      // including a closed panel, for shortcuts and Escape. Host edits still apply.
      if action.consumesKey || input == .escape { decision.detailsSession = snap.detailsSession }
      switch action {
      case .consumeAndAcceptSuggestion(let index, let text),
           .consumeAndPreviewTruncated(let index, let text),
           .consumeAndCycleSuggestion(let index, let text):
        guard snap.tokens.indices.contains(index), snap.tokens[index].text == text,
              snap.tokens[index].focusToken == snap.focusToken else {
          return nil
        }
        decision.token = snap.tokens[index]
        if case .consumeAndAcceptSuggestion = action, snap.usesEditorInput {
          let key = AcceptedKeyText(processID: snap.expectedPID, layout: snap.layout)
          snap.approval = (key, snap.tokens[index].generationID)
          decision.acceptedKey = key
        }
        if case .consumeAndCycleSuggestion = action { decision.truncated = true }
        snap.tokens = []
      case .consumeAndToggleDetails, .consumeAndRefresh: break
      case .dismissGhostAndPassThrough, .passThrough:
        // Escape can retire earlier draft endings even if the most recent
        // edit produced no visible reply. It still belongs to the editor.
        if input == .escape, action == .passThrough, !hadActiveWork,
           snap.machine.isAllowedContext, snap.draftOrigin != nil { return decision }
        // Observe a possible send even when draft completions are disabled.
        // Return still goes straight through to the host application.
        guard action == .dismissGhostAndPassThrough || hadActiveWork || sendOrigin != nil else { return nil }
        snap.disarmReplies()
        let dismissal = UUID()
        snap.pendingDismissal = dismissal
        decision.dismissal = dismissal
      }
      if action.consumesKey { snap.heldShortcuts[keyCode] = .init(suppressedModifiers: mods) }
      return decision
    }

  guard let outcome else { return original }
  if outcome.ignoreRepeat { return nil }
  let input = outcome.input
  let acceptedKey = outcome.acceptedKey
  // A passed-through key must not turn into an acceptance if a row renders
  // between this callback and the coordinator's main-actor delivery.
  let delivery = InterceptedKeyDelivery(
    event: outcome.action.consumesKey || input == .escape || input == .returnOrEnter ? input : .otherPrintableOrEditingKey,
    expectedToken: outcome.token,
    expectedDetailsSession: outcome.detailsSession,
    isGhostTruncated: outcome.truncated,
    acceptedKey: acceptedKey,
    sendOrigin: outcome.sendOrigin
  )
  Task { @MainActor in
    await state.deliverKey(delivery, focus: outcome.focus, dismissal: outcome.dismissal)
  }
  if let acceptedKey {
    let applied = acceptedKey.withApprovedEdit(to: event) { apply in
      guard !isSecureInputEnabled(), let token = outcome.token else { return false }
      return state.locked.withLockUnchecked { snapshot in
        guard snapshot.approval?.key === acceptedKey,
              snapshot.machine.isAllowedContext, snapshot.pointerCheck == nil, snapshot.usesEditorInput,
              snapshot.expectedPID == acceptedKey.processID, snapshot.matchesDestination(target: target),
              snapshot.focusToken == token.focusToken, snapshot.heldShortcuts[keyCode]?.suppressedModifiers == mods,
              keyDownAction(keyCode, modifiers: mods, layout: snapshot.layout) == input,
              apply() else { return false }
        snapshot.approval = nil
        snapshot.readback = acceptedKey
        snapshot.heldShortcuts[keyCode]?.replacementCode = event.getIntegerValueField(.keyboardEventKeycode)
        return true
      }
    }
    guard applied else {
      RuntimeDiagnostics.record("Shortcut", "Edit expired or focus changed before insertion")
      return nil
    }
    return original
  }
  if outcome.action.consumesKey {
    RuntimeDiagnostics.record("Shortcut", "Verified shortcut intercepted")
    return nil
  }
  return original
}

func keyboardAction(for event: CGEvent, type: CGEventType, layout: ShortcutLayout = .us) -> KeyboardStateMachine.KeyEvent {
  if type == .scrollWheel { return .scrollOrWindowMoved }
  guard type == .keyDown else { return .mouseClick }
  return keyDownAction(event.getIntegerValueField(.keyboardEventKeycode), modifiers: keyModifiers(event.flags),
                       layout: layout)
}

private func keyModifiers(_ flags: CGEventFlags) -> KeyboardStateMachine.KeyModifiers {
  var mods: KeyboardStateMachine.KeyModifiers = []
  if flags.contains(.maskAlternate) { mods.insert(.option) }
  if flags.contains(.maskCommand) { mods.insert(.command) }
  if flags.contains(.maskControl) { mods.insert(.control) }
  if flags.contains(.maskShift) { mods.insert(.shift) }
  if flags.contains(.maskSecondaryFn) { mods.insert(.function) }
  return mods
}

private func keyDownAction(_ code: Int64, modifiers mods: KeyboardStateMachine.KeyModifiers,
                           layout: ShortcutLayout) -> KeyboardStateMachine.KeyEvent {
  switch code {
  case 48: return .tab(modifiers: mods)
  case 53: return .escape
  case 36, 76: return mods.isEmpty ? .returnOrEnter : .otherPrintableOrEditingKey
  default: break
  }
  // Preserve the system capture chords even on symbol rows and unavailable layouts.
  if mods.contains(.command), code == 20 || code == 21 || code == 23 {
    let physical = KeyboardStateMachine.KeyEvent.numberKey(code == 23 ? 5 : Int(code) - 17, modifiers: mods)
    if physical.isScreenshotShortcut { return physical }
  }
  if mods == .shift, let number = layout.shiftedDigit(code) {
    return .numberKey(number, modifiers: [])
  }
  let binding = layout[code]
  if let number = binding.number { return .numberKey(number, modifiers: mods) }
  switch binding {
  case .d: return .keyD(modifiers: mods)
  case .r: return .keyR(modifiers: mods)
  default: return .otherPrintableOrEditingKey
  }
}
