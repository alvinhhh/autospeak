import AppKit
import ApplicationServices
import AutospeakCore
import Carbon

@MainActor final class AccessibilityTracker: NSObject {
  var onSnapshotChange: ((FocusedComposerSnapshot?) -> Void)?
  var onAppDeparture: (() -> Void)?
  var onPrivacyBoundary: (() -> Void)?
  var onDiscardInterruptedReply: (() -> Void)?
  private var interruptedField: AXUIElement?
  private var interruption: Task<Void, Never>?
  private var denied = false
  var recoveringEditor: Bool { interruptedField != nil }

  private func privacyBoundary() {
    denied = true
    endInterruption()
    onPrivacyBoundary?()
  }

  private func endInterruption(returningTo field: AXUIElement? = nil) {
    guard let interruptedField else { return }
    if field.map({ CFEqual($0, interruptedField) }) != true { onDiscardInterruptedReply?() }
    self.interruptedField = nil
    interruption?.cancel()
    interruption = nil
  }

  /// Some chat apps briefly move focus to a parent element during layout.
  /// The panel and keyboard are disarmed immediately. Only a new, complete
  /// read of the same element can reuse the earlier response.
  private func retryInterruptedEditor(_ field: AXUIElement) {
    interruptedField = field
    interruption = Task { @MainActor [weak self] in
      for delay in [45, 110, 210, 410] {
        do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
        guard !Task.isCancelled, self?.recoveringEditor == true else { return }
        self?.refresh()
      }
      if !Task.isCancelled { self?.endInterruption() }
    }
  }
  var onTranscriptChange: (() -> Void)?

  private let configProvider: () -> AutospeakConfig
  private let privacy = PrivacyGuard()
  private var previous: FocusedComposerSnapshot?
  private var activeElement: AXUIElement?
  private var activeFocusToken: UUID?
  private var anchor: ConversationAnchor?
  private var timer: Timer?
  private var scheduledRefresh: Task<Void, Never>?
  private var observer: AXObserver?
  private var observedElement: AXUIElement?
  private var observedWindow: AXUIElement?
  private var observedPID: pid_t?
  private var observedTranscript: TranscriptWatch?
  private var transcriptTask: Task<Void, Never>?
  private var nextTranscriptCheck = Date.distantPast
  private static let transcriptEvents = ["AXRowCountChanged", "AXLiveRegionChanged", "AXValueChanged", "AXCreated"]
  private var enhancedPID: pid_t?
  private var nextEnhanceRetryAt: Date = .distantPast

  init(configProvider: @escaping () -> AutospeakConfig = { AutospeakConfig() }) {
    self.configProvider = configProvider
    super.init()
  }

  func requestAccessibilityPermissionIfNeeded() {
    if !AXIsProcessTrusted() {
      _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
  }

  func start() {
    stop()
    for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(
        self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
    }
    refresh()
  }

  // A switch can report the incoming app first and the outgoing Electron app
  // afterwards with PID -1. Keep a verified field only if it is still in front.
  nonisolated static func isLateDeactivation(
    departingPID: pid_t, departingBundle: String?, foregroundPID: pid_t, foregroundBundle: String?,
    trackedPID: pid_t, trackedBundle: String
  ) -> Bool {
    guard matchesFocusedProcess(workspacePID: foregroundPID, focusedPID: trackedPID,
                                bundleID: trackedBundle, focusedBundleID: foregroundBundle) else { return false }
    if departingPID > 0 { return departingPID != trackedPID }
    return departingBundle != nil && departingBundle != trackedBundle
  }

  @objc private func workspaceChanged(_ notification: Notification) {
    let foreground = NSWorkspace.shared.frontmostApplication
    let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    let activating = notification.name == NSWorkspace.didActivateApplicationNotification
    if !activating, let app, let foreground, let previous,
       Self.isLateDeactivation(departingPID: app.processIdentifier, departingBundle: app.bundleIdentifier,
                               foregroundPID: foreground.processIdentifier, foregroundBundle: foreground.bundleIdentifier,
                               trackedPID: previous.processID, trackedBundle: previous.bundleIdentifier) { return }
    if activating, let app, let foreground, let previous,
       Self.matchesFocusedProcess(workspacePID: app.processIdentifier, focusedPID: previous.processID,
                                  bundleID: previous.bundleIdentifier, focusedBundleID: app.bundleIdentifier),
       Self.matchesFocusedProcess(workspacePID: foreground.processIdentifier, focusedPID: previous.processID,
                                  bundleID: previous.bundleIdentifier, focusedBundleID: foreground.bundleIdentifier) {
      // A repeated activation for the current app still needs to verify the
      // window, element, route and draft before replacing the reply.
      refresh()
      return
    }

    timer?.invalidate()
    timer = nil
    scheduledRefresh?.cancel()
    scheduledRefresh = nil
    detach()
    let hadFocus = previous != nil
    clearCachedFocus()
    if hadFocus {
      if !IsSecureEventInputEnabled(), let onAppDeparture { onAppDeparture() }
      else { onSnapshotChange?(nil) }
    }
    // Drop the old keyboard target synchronously. Let AX settle before reading
    // the new one. A late departure must never cancel the only pending read.
    let bundle = activating ? app?.bundleIdentifier ?? foreground?.bundleIdentifier : foreground?.bundleIdentifier
    let config = configProvider()
    if IsSecureEventInputEnabled() || !config.isEnabled ||
       config.excludedBundleIDs.contains(where: { $0.lowercased() == bundle?.lowercased() }) {
      privacyBoundary()
    }
    if let bundle, privacy.isSupportedBundle(bundle, config: config) {
      scheduleRefresh()
    }
  }

  private func detach() {
    transcriptTask?.cancel()
    transcriptTask = nil
    observedTranscript = nil
    nextTranscriptCheck = .distantPast
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
    observer = nil
    observedElement = nil
    observedWindow = nil
    observedPID = nil
  }

  func stop() {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    timer?.invalidate()
    timer = nil
    scheduledRefresh?.cancel()
    scheduledRefresh = nil
    detach()
    enhancedPID = nil
    nextEnhanceRetryAt = .distantPast
    clearCachedFocus()
  }

  func clearCachedFocus() {
    endInterruption()
    previous = nil
    activeElement = nil
    activeFocusToken = nil
    anchor = nil
  }

  func recheckFocus() {
    let hadFocus = previous != nil
    clearCachedFocus()
    if hadFocus { onSnapshotChange?(nil) }
    refresh()
  }

  func recheckAfterPointer() {
    guard let previous else { return }
    refresh()
    if previous.matchesComposer(self.previous) { scheduleTranscriptCheck() }
  }

  func conversationAnchor(for snapshot: FocusedComposerSnapshot) -> ConversationAnchor? {
    guard let previous, previous.matchesComposer(snapshot), activeFocusToken == snapshot.focusToken,
          case .allow(let app) = privacy.evaluate(snapshot: snapshot, config: configProvider()),
          let anchor, anchor.app == app else { return nil }
    return ConversationAnchor(path: anchor.path, app: app, settings: configProvider().conversation)
  }

  func watchTranscript(_ watch: TranscriptWatch, for snapshot: FocusedComposerSnapshot) {
    guard let observer, snapshot.processID == observedPID, snapshot.focusToken == activeFocusToken,
          snapshot.matchesComposer(previous), observedTranscript?.element != watch.element else { return }
    if let old = observedTranscript {
      for event in Self.transcriptEvents {
        AXObserverRemoveNotification(observer, old.element, event as CFString)
      }
    }
    observedTranscript = watch
    for event in Self.transcriptEvents {
      AXObserverAddNotification(observer, watch.element, event as CFString, Unmanaged.passUnretained(self).toOpaque())
    }
  }

  private func scheduleTranscriptCheck() {
    guard transcriptTask == nil, let token = activeFocusToken else { return }
    let delay = max(0.05, nextTranscriptCheck.timeIntervalSinceNow)
    transcriptTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled, let self else { return }
      self.transcriptTask = nil
      guard self.activeFocusToken == token else { return }
      self.nextTranscriptCheck = Date().addingTimeInterval(0.4)
      self.onTranscriptChange?()
    }
  }

  /// Verifies that `snapshot` still maps to the exact focused `AXUIElement`, conversation metadata, geometry, and (optionally) exact draft state.
  func resolveVerifiedElement(for snapshot: FocusedComposerSnapshot, requireInlineTarget: Bool = true) -> AXUIElement? {
    guard let expectedElement = activeElement,
          activeFocusToken == snapshot.focusToken,
          snapshot.hasKeyboardFocus,
          let (live, currentField, _, _) = read(),
          CFEqual(currentField, expectedElement),
          live.matchesFocusTarget(snapshot, allowInputReflow: !requireInlineTarget),
          !live.isSecureField,
          !live.isPrivateWindow,
          !IsSecureEventInputEnabled()
    else { return nil }
    if requireInlineTarget && !live.canSuggestInline { return nil }
    return currentField
  }

  func readLiveSnapshot() -> FocusedComposerSnapshot? {
    denied = false
    if let live = read() { return live.0 }
    // A transient AX read can also occur between tracker notifications.
    // Retry once, synchronously, only within the same verified foreground
    // process. Never substitute the last snapshot for a failed read.
    guard !denied, let previous, previous.isEmpty, let activeElement,
          previous.processID > 0, previous.processID == NSWorkspace.shared.frontmostApplication?.processIdentifier,
          let (fresh, field, _, _) = read(), CFEqual(field, activeElement),
          fresh.matchesComposer(previous) else { return nil }
    return fresh
  }

  nonisolated static func attr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else {
      return nil
    }
    return value
  }

  static func element(_ object: CFTypeRef?) -> AXUIElement? {
    guard let object, CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
    return (object as! AXUIElement)
  }

  private static func attributes(_ node: AXUIElement, _ names: [String]) -> [Any]? {
    var result: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(node, names as CFArray, [], &result) == .success,
          let values = result as? [Any], values.count == names.count else { return nil }
    return values
  }

  private static func rect(_ object: CFTypeRef) -> CGRect? {
    var rect = CGRect.zero
    guard CFGetTypeID(object) == AXValueGetTypeID(),
          AXValueGetValue(object as! AXValue, .cgRect, &rect),
          rect.width > 0, rect.height > 0 else { return nil }
    return rect
  }

  private func frame(_ e: AXUIElement) -> CGRect? {
    var p = CGPoint.zero
    var s = CGSize.zero
    let pair = Self.attributes(e, ["AXPosition", "AXSize"])
    guard let a = pair.map({ $0[0] as CFTypeRef }) ?? Self.attr(e, "AXPosition"),
      let b = pair.map({ $0[1] as CFTypeRef }) ?? Self.attr(e, "AXSize"),
      CFGetTypeID(a) == AXValueGetTypeID(), CFGetTypeID(b) == AXValueGetTypeID(),
      AXValueGetValue(a as! AXValue, .cgPoint, &p), AXValueGetValue(b as! AXValue, .cgSize, &s),
      s.width > 0, s.height > 0
    else { return nil }
    return CGRect(origin: p, size: s)
  }

  nonisolated static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
    abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
  }

  private func resolveUnambiguousWindowID(pid: pid_t, bounds: CGRect, title: String, window: AXUIElement) -> UInt32? {
    // Do not bridge every window's metadata to a Swift dictionary just
    // to reject it by PID. Keep the full ambiguity and hit-test checks.
    let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [NSDictionary] ?? []
    let closeMatches = rows.compactMap { row -> (id: UInt32, name: String?)? in
      guard row[kCGWindowOwnerPID as String] as? Int32 == pid,
        row[kCGWindowLayer as String] as? Int == 0,
        let number = row[kCGWindowNumber as String] as? UInt32,
        let dict = row[kCGWindowBounds as String] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: dict)
      else { return nil }
      let dist = Self.distance(bounds, rect)
      guard dist < 4 else { return nil }
      let name = row[kCGWindowName as String] as? String
      return (number, name)
    }
    return Self.chooseWindowID(matches: closeMatches, title: title) {
      verifiedHit(on: window, bounds: bounds)
    }
  }

  nonisolated static func chooseWindowID(matches: [(id: UInt32, name: String?)], title: String, verifiedHit: () -> UInt32?) -> UInt32? {
    guard !matches.isEmpty else { return nil }
    if matches.count == 1 { return matches[0].id }
    if !title.isEmpty {
      let titled = matches.filter { $0.name == title }
      if titled.count == 1 { return titled[0].id }
    }
    guard let hit = verifiedHit(), matches.contains(where: { $0.id == hit }) else { return nil }
    return hit
  }

  private func verifiedHit(on window: AXUIElement, bounds: CGRect) -> UInt32? {
    // Equal-sized Chrome windows can expose different AX and WindowServer titles.
    // Bind both hit tests to the same point and ensure the ordering stayed stable.
    guard let primary = NSScreen.screens.first else { return nil }
    let point = CGPoint(x: bounds.midX, y: bounds.midY)
    let appKitPoint = CGPoint(x: point.x, y: primary.frame.maxY - point.y)
    let hit = NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: 0)
    guard hit > 0, let number = UInt32(exactly: hit)
    else { return nil }
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
          let element,
          CFEqual(element, window) || Self.element(Self.attr(element, "AXWindow")).map({ CFEqual($0, window) }) == true,
          NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: 0) == hit
    else { return nil }
    return number
  }

  private func detectPrivateWindow(metadata: [Any], url: String?) -> Bool {
    let privateMarkers = ["private browsing", "incognito", "inprivate", "private window"]
    let candidates = metadata.compactMap { $0 as? String } + [url ?? ""]
    let combined = candidates.joined(separator: " ").lowercased()
    return privateMarkers.contains(where: { combined.contains($0) })
  }

  private static func documentURL(_ element: AXUIElement) -> String? {
    let doc = attr(element, "AXDocument") ?? attr(element, "AXURL")
    guard let raw = (doc as? URL)?.absoluteString ?? doc as? String, !raw.isEmpty else { return nil }
    return raw
  }

  /// Resolves the OUTERMOST `AXWebArea` strictly through a COMPLETE ancestry walk to `window`.
  /// Binds URL and viewport frame to the SAME outermost document and rejects cross-origin nested frames.
  private func resolveTopLevelDocument(
    from field: AXUIElement,
    window: AXUIElement,
    windowBounds: CGRect,
    rejectMessageBubble: Bool = false
  ) -> (reachedWindow: Bool, url: String?, contentFrame: CGRect?, path: [AXUIElement]) {
    var webAreas: [(element: AXUIElement, url: String?)] = []
    var path: [AXUIElement] = []
    var ancestor: AXUIElement? = field
    var reachedWindow = false
    let keys = rejectMessageBubble ? ["AXRole", "AXParent", "AXIdentifier"] : ["AXRole", "AXParent"]
    for _ in 0..<64 {
      guard let e = ancestor else { break }
      path.append(e)
      guard let values = Self.attributes(e, keys) else { break }
      if rejectMessageBubble && values[2] as? String == "TranscriptCollectionView" { break }
      if values[0] as? String == "AXWebArea" {
        webAreas.append((e, Self.documentURL(e)))
      }
      if CFEqual(e, window) {
        reachedWindow = true
        break
      }
      ancestor = Self.element(values[1] as CFTypeRef)
    }
    guard reachedWindow else { return (false, nil, nil, []) }

    // Bind URL and viewport strictly to the SAME outermost AXWebArea (never mix inner URL with outer viewport).
    guard let outermost = webAreas.last else {
      return (true, Self.documentURL(window), nil, path)
    }
    guard let outerURL = outermost.url,
          let outerOrigin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: outerURL)
    else {
      return (false, nil, nil, [])
    }
    // Reject if the focused element lives inside a nested iframe with a different or unverifiable origin.
    if webAreas.count > 1 {
      for inner in webAreas.dropLast() {
        guard let innerURL = inner.url,
              let innerOrigin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: innerURL),
              innerOrigin.host == outerOrigin.host
        else {
          return (false, nil, nil, [])
        }
      }
    }
    let webFrame = frame(outermost.element)?.intersection(windowBounds)
    let validWebFrame = webFrame.flatMap { (!$0.isNull && $0.width >= 40 && $0.height >= 40) ? $0 : nil }
    return (true, outerURL, validWebFrame, path)
  }

  // Discord and Instagram expose structural characters in their empty editors.
  // Verify the single empty line's structure before treating either representation as blank.
  nonisolated static func isEmptyEditor<Node>(
    _ field: Node, bundleID: String, url: String?, role: String, count: Int?, placeholder: String?,
    attribute: (Node, String) -> Any?
  ) -> Bool {
    if count == 0 || count == nil {
      let value = attribute(field, "AXValue") as? String
      return value == "" || (value == nil && count == 0)
    }
    guard count == 1 || count == 2, role == "AXTextArea", let url,
          let origin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: url),
          let lines = attribute(field, "AXChildren") as? [Node], lines.count == 1,
          attribute(lines[0], "AXRole") as? String == "AXGroup",
          attribute(lines[0], "AXValue") as? String == "",
          let leaves = attribute(lines[0], "AXChildren") as? [Node]
    else { return false }
    if origin.host == "www.instagram.com" || origin.host == "instagram.com" {
      return origin.segments.first == "direct" && count == 1 && leaves.isEmpty &&
        attribute(field, "AXValue") as? String == "\n" &&
        !(placeholder ?? "").isEmpty
    }
    guard count == 2,
          bundleID.lowercased() != "com.apple.mobilesms",
          origin.host == "discord.com" || origin.host.hasSuffix(".discord.com"), origin.segments.first == "channels",
          attribute(field, "AXValue") as? String == "\u{feff}\n",
          leaves.count == 1, attribute(leaves[0], "AXRole") as? String == "AXStaticText",
          attribute(leaves[0], "AXValue") as? String == "\u{feff}"
    else { return false }
    return true
  }

  nonisolated static func matchesFocusedProcess(workspacePID: pid_t, focusedPID: pid_t, bundleID: String, focusedBundleID: String?) -> Bool {
    focusedPID > 0 && (workspacePID == -1 || workspacePID == focusedPID) && focusedBundleID == bundleID
  }

  /// Messages exposes the selected bubble as a text area too. Look alongside the
  /// transcript for the actual editor without reading or focusing the bubble.
  nonisolated static func messagesPreview<Node>(
    path: [Node], attribute: (Node, String) -> Any?
  ) -> Node? {
    guard let index = path.firstIndex(where: { attribute($0, "AXIdentifier") as? String == "TranscriptCollectionView" }),
          path.indices.contains(index + 1),
          let siblings = attribute(path[index + 1], "AXChildren") as? [Node], siblings.count <= 12
    else { return nil }
    let entries = siblings.filter { attribute($0, "AXIdentifier") as? String == "MessageEntryView" }
    guard entries.count == 1, let entry = entries.first,
          let controls = attribute(entry, "AXChildren") as? [Node], controls.count <= 16 else { return nil }
    let editors = controls.filter { ["AXTextField", "AXTextArea"].contains(attribute($0, "AXRole") as? String ?? "") }
    return editors.count == 1 ? editors.first : nil
  }

  // A click can leave focus on the selected thread or on a message action.
  // An empty composer can preview a reply there, but cannot intercept keys.
  private func previewComposer(root: AXUIElement, focused: AXUIElement, path: [AXUIElement],
                               url: String?, bounds: CGRect, bundleID: String, config: AutospeakConfig) -> AXUIElement? {
    guard let role = Self.attr(focused, "AXRole") as? String else { return nil }
    let isNavigation = ["AXCheckBox", "AXLink", "AXRow", "AXButton", "AXGroup", "AXCell"].contains(role)
    if bundleID.lowercased() == "com.apple.mobilesms" {
      let isBubble = role == "AXTextArea" && Self.attr(focused, "AXIdentifier") as? String == "CKBalloonTextView"
      guard config.enabledApps.contains(.messages), isNavigation || isBubble else { return nil }
      if let editor = Self.messagesPreview(path: path, attribute: Self.attr) { return editor }
      guard isNavigation, path.contains(where: {
        Self.attr($0, "AXIdentifier") as? String == "CKConversationListCollectionView"
      }) else { return nil }
    } else {
      guard isNavigation, let url, let origin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: url),
            origin.segments.count >= 3,
            (config.enabledApps.contains(.instagram) && ["instagram.com", "www.instagram.com"].contains(origin.host)
             && origin.segments.prefix(2) == ["direct", "t"]) ||
            (config.enabledApps.contains(.discord) && origin.host == "discord.com" && origin.segments[0] == "channels") else { return nil }
      let eligible = path.contains { node in
        let subrole = Self.attr(node, "AXSubrole") as? String
        if subrole == "AXLandmarkNavigation" { return true }
        if origin.host == "discord.com" {
          guard let key = Self.attr(node, "AXDOMIdentifier") as? String else { return false }
          return MessageTimestamps.discordID(key, inChannel: origin.segments[2]) != nil
        }
        return subrole == "AXDocumentArticle"
      }
      guard eligible else { return nil }
    }
    for offset: CGFloat in [30, 37, 25] {
      var hit: AXUIElement?
      guard AXUIElementCopyElementAtPosition(root, Float(bounds.minX + bounds.width * 0.61),
                                             Float(bounds.maxY - offset), &hit) == .success else { continue }
      for _ in 0..<5 {
        guard let candidate = hit, let candidateRole = Self.attr(candidate, "AXRole") as? String else { break }
        if ["AXTextArea", "AXTextField"].contains(candidateRole) { return candidate }
        guard ["AXGroup", "AXStaticText"].contains(candidateRole) else { break }
        hit = Self.element(Self.attr(candidate, "AXParent"))
      }
    }
    return nil
  }

  nonisolated static func selection(_ field: AXUIElement, key: String = "AXSelectedTextRange") -> CFRange? {
    range(attr(field, key))
  }

  private nonisolated static func range(_ object: CFTypeRef?) -> CFRange? {
    var result = CFRange()
    guard let value = object, CFGetTypeID(value) == AXValueGetTypeID(),
          AXValueGetValue(value as! AXValue, .cfRange, &result) else { return nil }
    return result
  }

  private func caretBounds(_ field: AXUIElement, at position: Int, inside box: CGRect) -> CGRect? {
    func bounds(_ location: Int, length: Int) -> CGRect? {
      var range = CFRange(location: location, length: length)
      var result: CFTypeRef?
      var rect = CGRect.zero
      guard let input = AXValueCreate(.cfRange, &range),
            AXUIElementCopyParameterizedAttributeValue(field, "AXBoundsForRange" as CFString, input, &result) == .success,
            let result, CFGetTypeID(result) == AXValueGetTypeID(), AXValueGetValue(result as! AXValue, .cgRect, &rect),
            rect.height >= 6, rect.width >= 0, rect.width < box.width / 2,
            box.insetBy(dx: -1, dy: -2).contains(CGPoint(x: rect.maxX, y: rect.midY))
      else { return nil }
      return CGRect(x: rect.maxX, y: max(rect.minY, box.minY), width: 0, height: min(rect.height, box.height))
    }
    if let caret = bounds(position, length: 0) { return caret }
    return position > 0 ? bounds(position - 1, length: 1) : nil
  }

  nonisolated static func draftText(_ value: String, selection: CFRange, web: Bool) -> String? {
    guard selection.length == 0, selection.location > 0 else { return nil }
    var text = value
    if web && text.last == "\n" { text.removeLast() }
    guard selection.location == text.utf16.count, !text.contains("\u{feff}"),
          DraftCompletion.canComplete(text) else { return nil }
    return text
  }

  private struct EditorState {
    let count: Int?
    var selection: CFRange?
    var marked: CFRange?
  }

  // Reuse the same length for empty detection and draft validation. Query
  // selection and IME state only when completion is enabled for this field.
  private func editorState(_ field: AXUIElement, readDraft: Bool) -> EditorState {
    guard readDraft else { return EditorState(count: Self.attr(field, "AXNumberOfCharacters") as? Int) }
    let keys = ["AXMarkedTextRange", "AXSelectedTextRange", "AXNumberOfCharacters"]
    let state = Self.attributes(field, keys)
    func value(_ i: Int) -> CFTypeRef? {
      if let state { return state[i] as CFTypeRef }
      return Self.attr(field, keys[i])
    }
    return EditorState(count: value(2) as? Int, selection: Self.range(value(1)), marked: Self.range(value(0)))
  }

  private func verifiedDraft(_ field: AXUIElement, state: EditorState, app: SupportedChatApp, box: CGRect) -> (text: String, caret: CGRect)? {
    guard (state.marked?.length ?? 0) == 0,
          let selection = state.selection, selection.length == 0, selection.location > 0,
          let count = state.count,
          count > 0, count <= DraftCompletion.maximumLength + 1,
          let raw = Self.attr(field, "AXValue") as? String,
          let text = Self.draftText(raw, selection: selection, web: app != .messages) else { return nil }
    if let caret = caretBounds(field, at: selection.location, inside: box) { return (text, caret) }
    // Chromium sometimes has no range geometry but exposes the full single line as
    // one text leaf. Its right edge is usable only when it represents the entire draft.
    guard app != .messages, let lines = Self.attr(field, "AXChildren") as? [AXUIElement], lines.count == 1,
          let leaves = Self.attr(lines[0], "AXChildren") as? [AXUIElement], leaves.count == 1,
          Self.attr(leaves[0], "AXRole") as? String == "AXStaticText",
          Self.attr(leaves[0], "AXValue") as? String == text,
          let line = frame(leaves[0]), line.height < 38, line.maxX < box.maxX - 10,
          line.minX >= box.minX - 1, line.minX < box.minX + 10, abs(line.midY - box.midY) < 5 else { return nil }
    return (text, CGRect(x: line.maxX, y: line.minY, width: 0, height: line.height))
  }

  func read() -> (FocusedComposerSnapshot, AXUIElement, AXUIElement, ConversationAnchor)? {
    let config = configProvider()
    guard AXIsProcessTrusted() else { privacyBoundary(); return nil }
    guard !IsSecureEventInputEnabled() else {
      privacyBoundary()
      RuntimeDiagnostics.record("Focus", "Secure input is active")
      return nil
    }
    guard let app = NSWorkspace.shared.frontmostApplication,
          let id = app.bundleIdentifier
    else { return nil }

    guard privacy.isSupportedBundle(id, config: config) else {
      RuntimeDiagnostics.record("Focus", "Outside enabled applications")
      return nil
    }

    // Electron can register a frontmost Launch Services record with PID -1.
    // Resolve the actual focused process through AX and require both identities to agree.
    guard let root = Self.element(Self.attr(AXUIElementCreateSystemWide(), "AXFocusedApplication"))
    else {
      RuntimeDiagnostics.record("Focus", "Waiting for a focused application")
      return nil
    }
    var pid: pid_t = 0
    guard AXUIElementGetPid(root, &pid) == .success, Self.matchesFocusedProcess(
            workspacePID: app.processIdentifier, focusedPID: pid, bundleID: id,
            focusedBundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    else {
      RuntimeDiagnostics.record("Focus", "Waiting for foreground process confirmation")
      return nil
    }
    // Do not change the editor's accessibility mode if it already exposes its focused element.
    let lowerID = id.lowercased()
    let isElectronApp = lowerID.contains("discord")
    let isChromiumBrowser = ["chrome", "brave", "edgemac", "thebrowser.browser", "chromium"].contains(where: lowerID.contains)
    if (isElectronApp || isChromiumBrowser), enhancedPID != pid, Date() >= nextEnhanceRetryAt {
      if Self.element(Self.attr(root, "AXFocusedUIElement")) != nil {
        enhancedPID = pid
      } else if isElectronApp {
        if AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
          enhancedPID = pid
        } else {
          nextEnhanceRetryAt = Date().addingTimeInterval(2.0)
        }
      } else {
        // Only enable AXEnhancedUserInterface on Chromium browsers if the focused element isn't already exposed.
        if AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success {
          enhancedPID = pid
        } else {
          nextEnhanceRetryAt = Date().addingTimeInterval(2.0)
        }
      }
    }

    guard let focus = Self.attributes(root, ["AXFocusedUIElement", "AXFocusedWindow"]),
          let focused = Self.element(focus[0] as CFTypeRef),
          let window = Self.element(focus[1] as CFTypeRef),
          let metadata = Self.attributes(window, ["AXTitle", "AXDescription", "AXSubrole", "AXIdentifier", "AXFrame"]),
          let bounds = Self.rect(metadata[4] as CFTypeRef) ?? frame(window)
    else {
      RuntimeDiagnostics.record("Focus", "Waiting for a visible composer")
      return nil
    }

    let windowTitle = metadata[0] as? String ?? ""
    let isBrowser = config.enabledBrowserBundleIDs.contains(where: { $0.lowercased() == id.lowercased() })
    var field = focused
    let isMessages = lowerID == "com.apple.mobilesms"
    let isMessageEditor = isMessages && Self.attr(focused, "AXRole") as? String == "AXTextField"
    var docResult = resolveTopLevelDocument(from: focused, window: window, windowBounds: bounds,
                                           rejectMessageBubble: isMessageEditor)
    // Require a completed ancestry walk binding the focused field to the focused window.
    guard docResult.reachedWindow else {
      RuntimeDiagnostics.record("Focus", "Waiting for a verified chat window")
      return nil
    }
    let url = docResult.url
    let isPrivate = detectPrivateWindow(metadata: metadata, url: url)
    guard privacy.isWindowMetadataAllowed(windowTitle: windowTitle, browserURL: url,
                                          isPrivateWindow: isPrivate, config: config) else {
      privacyBoundary()
      return nil
    }
    if !isMessageEditor, let preview = previewComposer(root: root, focused: focused, path: docResult.path,
                                     url: url, bounds: docResult.contentFrame ?? bounds,
                                     bundleID: id, config: config) {
      let document = resolveTopLevelDocument(from: preview, window: window, windowBounds: bounds)
      guard document.reachedWindow, document.url == url,
            document.contentFrame == docResult.contentFrame else { return nil }
      field = preview
      docResult = document
    }
    if isMessages && !isMessageEditor, docResult.path.contains(where: {
      Self.attr($0, "AXIdentifier") as? String == "TranscriptCollectionView"
    }) { return nil }
    guard let info = Self.attributes(field, ["AXRole", "AXSubrole", "AXDescription", "AXTitle", "AXPlaceholderValue", "AXFrame"]),
          let box = Self.rect(info[5] as CFTypeRef) ?? frame(field) else { return nil }
    let hasKeyboardFocus = CFEqual(field, focused)

    // Evaluate FULL eligibility BEFORE reading AXNumberOfCharacters or AXValue.
    let role = info[0] as? String ?? ""
    let subrole = info[1] as? String
    let rawDescription = info[2] as? String
    let fieldTitle = info[3] as? String
    let axDescription = [rawDescription, fieldTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    let placeholder = info[4] as? String
    let secure =
      IsSecureEventInputEnabled() || role == "AXSecureTextField" || subrole == "AXSecureTextField"
    guard case .allow(let chatApp) = privacy.evaluateEligibility(
      bundleIdentifier: id,
      windowTitle: windowTitle,
      browserURL: url,
      isPrivateWindow: isPrivate,
      axRole: role,
      axSubrole: subrole,
      axDescription: axDescription.isEmpty ? nil : axDescription,
      placeholderValue: placeholder,
      isSecureField: secure,
      config: config
    ) else {
      if secure { privacyBoundary() }
      RuntimeDiagnostics.record("Focus", "Outside an eligible chat composer")
      return nil
    }

    let contentFrame: CGRect?
    if let webContentFrame = docResult.contentFrame {
      contentFrame = webContentFrame
    } else if isBrowser {
      RuntimeDiagnostics.record("Focus", "Unable to verify the browser conversation bounds.", issue: true)
      return nil
    } else {
      let titleBarHeight: CGFloat = 38
      let nativeContent = CGRect(
        x: bounds.minX,
        y: bounds.minY + min(titleBarHeight, bounds.height * 0.2),
        width: bounds.width,
        height: max(0, bounds.height - min(titleBarHeight, bounds.height * 0.2))
      )
      contentFrame = (nativeContent.height >= 40) ? nativeContent : nil
    }

    guard let windowID = resolveUnambiguousWindowID(pid: pid, bounds: bounds, title: windowTitle, window: window) else {
      RuntimeDiagnostics.record("Focus", "Unable to identify the chat window. Bring it to the front.", issue: true)
      return nil
    }

    // Positive-evidence empty detection ONLY AFTER full eligibility approval.
    let readDraft = hasKeyboardFocus && config.conversation.continueWhileTyping && (role == "AXTextField" || role == "AXTextArea")
    let state = editorState(field, readDraft: readDraft)
    let empty = Self.isEmptyEditor(field, bundleID: id, url: url, role: role, count: state.count,
                                   placeholder: placeholder, attribute: Self.attr)

    let token: UUID
    if let prevElement = activeElement,
       let prevToken = activeFocusToken,
       let prev = previous,
       CFEqual(prevElement, field),
       prev.processID == pid,
       prev.windowID == windowID,
       prev.windowTitle == windowTitle,
       prev.browserURL == url
    {
      token = prevToken
    } else {
      token = UUID()
    }

    let draft = !empty && readDraft ? verifiedDraft(field, state: state, app: chatApp, box: box) : nil
    let caret = empty ? caretBounds(field, at: 0, inside: box) : draft?.caret

    let snapshot = FocusedComposerSnapshot(
      focusToken: token,
      bundleIdentifier: id,
      appName: app.localizedName ?? id,
      windowTitle: windowTitle,
      browserURL: url,
      windowID: windowID,
      windowFrameAX: bounds,
      inputFrameAX: box,
      contentFrameAX: contentFrame,
      caretFrameAX: caret,
      axRole: role,
      axSubrole: subrole,
      axDescription: axDescription.isEmpty ? nil : axDescription,
      isSecureField: false,
      isPrivateWindow: isPrivate,
      isEmpty: empty,
      hasKeyboardFocus: hasKeyboardFocus,
      draft: draft?.text,
      placeholderValue: placeholder,
      processID: pid
    )
    RuntimeDiagnostics.record("Focus", empty ? "Verified empty composer" : (draft == nil ? "Composer contains a draft or has unknown length" : "Verified draft and end caret"))
    return (snapshot, field, window, ConversationAnchor(path: docResult.path, app: chatApp, settings: config.conversation))
  }

  // An edit often produces simultaneous selection, value and layout notifications.
  // Collapse the burst before asking the host for the full focus ancestry.
  private func scheduleRefresh() {
    guard scheduledRefresh == nil else { return }
    scheduledRefresh = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(8))
      guard !Task.isCancelled, let self else { return }
      self.scheduledRefresh = nil
      self.refresh()
    }
  }

  private func observe(pid: pid_t, field: AXUIElement?, window: AXUIElement?) {
    guard observedPID != pid || observedElement != field || observedWindow != window else { return }
    detach()
    var newObserver: AXObserver?
    guard pid > 0, AXObserverCreate(pid, { _, element, name, context in
      guard let context else { return }
      let tracker = Unmanaged<AccessibilityTracker>.fromOpaque(context).takeUnretainedValue()
      MainActor.assumeIsolated {
        if tracker.observedTranscript?.element == element || name as String == "AXCreated" {
          tracker.scheduleTranscriptCheck()
        } else {
          tracker.scheduleRefresh()
        }
      }
    }, &newObserver) == .success, let newObserver else { return }
    observer = newObserver
    observedPID = pid
    observedElement = field
    observedWindow = window
    func watch(_ target: AXUIElement, _ names: [String]) {
      for name in names {
        AXObserverAddNotification(newObserver, target, name as CFString, Unmanaged.passUnretained(self).toOpaque())
      }
    }
    watch(AXUIElementCreateApplication(pid), ["AXFocusedUIElementChanged", "AXFocusedWindowChanged"])
    if let field { watch(field, ["AXValueChanged", "AXSelectedTextChanged", "AXMoved", "AXResized", "AXUIElementDestroyed"]) }
    if let window { watch(window, ["AXMoved", "AXResized", "AXTitleChanged", "AXUIElementDestroyed"]) }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
  }

  private func refresh() {
    timer?.invalidate()
    timer = nil
    let foreground = NSWorkspace.shared.frontmostApplication
    let supported = foreground?.bundleIdentifier.map { privacy.isSupportedBundle($0, config: configProvider()) } == true
    denied = false
    let result = supported ? read() : nil
    if let (s, field, window, context) = result {
      endInterruption(returningTo: field)
      anchor = context
      activeElement = field
      activeFocusToken = s.focusToken
      observe(pid: s.processID, field: field, window: window)
    } else {
      if !supported || denied {
        endInterruption()
      } else if let previous, previous.isEmpty, previous.hasKeyboardFocus,
                let activeElement, let foreground, previous.bundleIdentifier == foreground.bundleIdentifier,
                previous.processID == foreground.processIdentifier || foreground.processIdentifier == -1 {
        retryInterruptedEditor(activeElement)
      }
      // Stay subscribed to focus changes in an enabled app even on a non-chat tab.
      // No timers, AX reads or event taps are needed in other applications.
      if supported, let pid = foreground?.processIdentifier, pid > 0 {
        observe(pid: pid, field: nil, window: nil)
      } else {
        detach()
      }
      anchor = nil
      activeElement = nil
      activeFocusToken = nil
    }
    if supported {
      // Some hosts omit AX notifications, especially during an Electron route transition.
      let delay = observer == nil ? 0.25 : (result == nil ? 2.0 : 1.0)
      timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.refresh() }
      }
      timer?.tolerance = delay * 0.1
    }
    let next = result?.0
    if next?.matchesComposer(previous) == true { return }
    if next != previous {
      previous = next
      onSnapshotChange?(next)
    }
  }

  func currentDisplayDescriptors() -> [DisplayDescriptor] {
    NSScreen.screens.enumerated().compactMap { i, screen in
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
      else { return nil }
      return .init(
        id: id, appKitFrame: screen.frame, scaleFactor: screen.backingScaleFactor, isPrimary: i == 0
      )
    }
  }
}
