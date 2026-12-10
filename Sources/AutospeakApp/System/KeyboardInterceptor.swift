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

  init(_ deliver: @escaping @MainActor @Sendable (InterceptedKeyDelivery) -> Void) {
    state = TapState(deliver)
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
    let pid = enabled ? (c.activeSnapshot?.processID ?? 0) : 0
    let next = LockedTapSnapshot(machine: m, expectedPID: pid, tokens: tokens)
    state.locked.withLock { $0 = next }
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

          let outcome: (action: KeyboardStateMachine.KeyAction, token: DisplayedSuggestionToken?, truncated: Bool)? =
            state.locked.withLock { snap in
              guard snap.machine.isAllowedContext, snap.expectedPID > 0 else { return nil }
              guard KeyboardStateMachine.matchesDestination(
                target: target, expected: snap.expectedPID,
                active: target == 0 && type == .keyDown &&
                  NSRunningApplication(processIdentifier: snap.expectedPID)?.isActive == true
              ) else { return nil }
              let truncatedBefore = snap.machine.isGhostTruncated
              let action = snap.machine.handle(key)
              switch action {
              case .consumeAndAcceptSuggestion(let index, let text):
                // Bind strictly to the exact row's token (fixes numbered Details shortcut vs inline ghost mismatch).
                guard snap.tokens.indices.contains(index), snap.tokens[index].text == text else {
                  return (.passThrough, nil, truncatedBefore)
                }
                let matchedToken = snap.tokens[index]
                snap.tokens = []
                return (action, matchedToken, truncatedBefore)
              case .consumeAndPreviewTruncated(let index, let text):
                guard snap.tokens.indices.contains(index), snap.tokens[index].text == text else {
                  return (.passThrough, nil, truncatedBefore)
                }
                let token = snap.tokens[index]
                snap.tokens = []
                return (action, token, truncatedBefore)
              case .consumeAndCycleSuggestion(let index, _):
                guard snap.tokens.indices.contains(index) else { return (.passThrough, nil, truncatedBefore) }
                let token = snap.tokens[index]
                // Clear acceptance tokens immediately until the newly cycled row is actually rendered and measured!
                snap.tokens = []
                snap.machine.isGhostVisible = false
                return (action, token, true)
              case .dismissGhostAndPassThrough:
                snap.tokens = []
                return (action, nil, truncatedBefore)
              default:
                return (action, nil, truncatedBefore)
              }
            }

          guard let outcome else { return original }
          if outcome.action == .passThrough {
            switch key {
            case .escape, .returnOrEnter, .otherPrintableOrEditingKey, .mouseClick,
              .scrollOrWindowMoved:
              break
            default: return original
            }
          }
          let delivery = InterceptedKeyDelivery(
            event: key,
            expectedToken: outcome.token,
            isGhostTruncated: outcome.truncated
          )
          Task { @MainActor in state.deliver(delivery) }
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

  func stop() { state.stop() }
}
