import AppKit
import AutospeakCore
import Carbon
import os

struct InterceptedKeyDelivery: Sendable {
  let event: KeyboardStateMachine.KeyEvent
  let expectedToken: DisplayedSuggestionToken?
  let isGhostTruncated: Bool
}

private struct LockedTapSnapshot: Sendable {
  var machine = KeyboardStateMachine()
  var expectedPID: Int32 = 0
  var frontmostPID: Int32 = 0
  var isBusy = false
  /// All valid suggestion tokens for the current generation, indexed identically to `machine.suggestions`.
  var tokens: [DisplayedSuggestionToken] = []
}

private final class TapState: @unchecked Sendable {
  let locked = OSAllocatedUnfairLock(initialState: LockedTapSnapshot())
  let deliver: @MainActor @Sendable (InterceptedKeyDelivery) -> Void
  var port: CFMachPort?
  var source: CFRunLoopSource?

  init(_ deliver: @escaping @MainActor @Sendable (InterceptedKeyDelivery) -> Void) {
    self.deliver = deliver
  }

  func stop() {
    if let source { CFRunLoopSourceInvalidate(source) }
    if let port { CFMachPortInvalidate(port) }
    source = nil
    port = nil
  }

  deinit { stop() }
}

@MainActor final class KeyboardInterceptor {
  private let state: TapState
  private var workspaceObserver: NSObjectProtocol?

  init(_ deliver: @escaping @MainActor @Sendable (InterceptedKeyDelivery) -> Void) {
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
      state?.locked.withLock { $0.frontmostPID = pid }
    }
  }

  func update(_ c: AutospeakCoordinator, enabled: Bool, ghostRendered: Bool, isGhostTruncated: Bool) {
    let tokens = enabled ? c.currentDisplayedTokens : []
    var m = KeyboardStateMachine()
    m.isAllowedContext = enabled && c.activeApp != nil && !IsSecureEventInputEnabled()
    m.isComposerEmpty = c.activeSnapshot?.isEmpty == true
    m.isGhostVisible = enabled && ghostRendered && c.isGhostVisible && !c.isBusy && !tokens.isEmpty
    m.isGhostTruncated = isGhostTruncated
    m.isDetailsOpen = c.isDetailsOpen
    m.suggestions = tokens.map(\.text)
    m.selectedSuggestionIndex = c.selectedSuggestionIndex
    let machine = m
    let pid = enabled ? (c.activeSnapshot?.processID ?? 0) : 0
    let activeWorkspacePID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let isBusy = c.isBusy
    state.locked.withLock { snap in
      snap.machine = machine
      snap.expectedPID = pid
      snap.isBusy = isBusy
      if activeWorkspacePID > 0 {
        snap.frontmostPID = activeWorkspacePID
      }
      snap.tokens = tokens
    }
  }

  func start() {
    guard state.port == nil else { return }
    let mask = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel].reduce(
      UInt64(0)
    ) { $0 | (1 << $1.rawValue) }
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, type, event, context in
          let original = Unmanaged.passUnretained(event)
          guard let context else { return original }
          let state = Unmanaged<TapState>.fromOpaque(context).takeUnretainedValue()
          if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = state.port {
              CGEvent.tapEnable(tap: port, enable: true)
              RuntimeDiagnostics.record("Keyboard", "Keyboard tap re-enabled")
            }
            return original
          }
          if IsSecureEventInputEnabled() { return original }

          let target = event.getIntegerValueField(.eventTargetUnixProcessID)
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
            case 36, 76: key = .returnOrEnter
            default: key = .otherPrintableOrEditingKey
            }
          }

          // Pure in-memory lock check — ZERO IPC (never call NSRunningApplication inside CGEventTap!).
          let outcome: (action: KeyboardStateMachine.KeyAction, token: DisplayedSuggestionToken?, truncated: Bool, shouldDeliver: Bool)? =
            state.locked.withLock { snap in
              guard snap.machine.isAllowedContext, snap.expectedPID > 0 else { return nil }
              let isFrontmost = snap.frontmostPID == snap.expectedPID || snap.frontmostPID == -1
              guard KeyboardStateMachine.matchesDestination(
                target: target,
                expected: snap.expectedPID,
                active: target == 0 && type == .keyDown && isFrontmost
              ) else { return nil }
              let truncatedBefore = snap.machine.isGhostTruncated
              let hadActiveWork = snap.machine.isGhostVisible || snap.isBusy
              let action = snap.machine.handle(key)
              switch action {
              case .consumeAndAcceptSuggestion(let index, let text):
                guard snap.tokens.indices.contains(index), snap.tokens[index].text == text else {
                  return (.passThrough, nil, truncatedBefore, false)
                }
                let matchedToken = snap.tokens[index]
                snap.tokens = []
                return (action, matchedToken, truncatedBefore, true)
              case .consumeAndPreviewTruncated(let index, let text):
                guard snap.tokens.indices.contains(index), snap.tokens[index].text == text else {
                  return (.passThrough, nil, truncatedBefore, false)
                }
                let token = snap.tokens[index]
                snap.tokens = []
                return (action, token, truncatedBefore, true)
              case .consumeAndCycleSuggestion(let index, _):
                guard snap.tokens.indices.contains(index) else { return (.passThrough, nil, truncatedBefore, false) }
                let token = snap.tokens[index]
                snap.tokens = []
                snap.machine.isGhostVisible = false
                return (action, token, true, true)
              case .consumeAndToggleDetails, .consumeAndRefresh:
                return (action, nil, truncatedBefore, true)
              case .dismissGhostAndPassThrough:
                snap.tokens = []
                return (action, nil, truncatedBefore, true)
              case .passThrough:
                // Only wake MainActor on passthrough keys (Backspace/typing/clicks) if an active ghost/request needs dismissal.
                return (action, nil, truncatedBefore, hadActiveWork)
              }
            }

          guard let outcome else { return original }
          if outcome.shouldDeliver {
            let delivery = InterceptedKeyDelivery(
              event: key,
              expectedToken: outcome.token,
              isGhostTruncated: outcome.truncated
            )
            Task { @MainActor in state.deliver(delivery) }
          }
          switch outcome.action {
          case .consumeAndAcceptSuggestion, .consumeAndPreviewTruncated, .consumeAndCycleSuggestion,
            .consumeAndToggleDetails, .consumeAndRefresh:
            RuntimeDiagnostics.record("Shortcut", "Verified shortcut intercepted")
            return nil
          default:
            return original
          }
        }, userInfo: Unmanaged.passUnretained(state).toOpaque())
    else {
      RuntimeDiagnostics.record("Keyboard", "Keyboard tap unavailable. Check Device Control and reopen Autospeak.", issue: true)
      return
    }
    state.port = port
    state.source = CFMachPortCreateRunLoopSource(nil, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), state.source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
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
}
