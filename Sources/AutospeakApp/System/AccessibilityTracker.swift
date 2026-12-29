import AppKit
import ApplicationServices
import AutospeakCore
import Carbon

@MainActor final class AccessibilityTracker: NSObject {
  var onSnapshotChange: ((FocusedComposerSnapshot?) -> Void)?
  var onStableFocus: (() -> Void)?
  var onAppDeparture: (() -> Void)?
  var onPrivacyBoundary: (() -> Void)?
  var onDiscardInterruptedReply: (() -> Void)?
  private var interruptedEditor: EditorIdentity<AXUIElement>?
  private var interruption: Task<Void, Never>?
  private var denied = false
  var recoveringEditor: Bool { interruptedEditor != nil }

  private func privacyBoundary() {
    denied = true
    endInterruption()
    onPrivacyBoundary?()
  }

  private func endInterruption(returningTo editor: EditorIdentity<AXUIElement>? = nil) {
    guard let interruptedEditor else { return }
    if editor != interruptedEditor { onDiscardInterruptedReply?() }
    self.interruptedEditor = nil
    interruption?.cancel()
    interruption = nil
  }

  /// Some chat apps briefly move focus to a parent element during layout.
  /// The panel and keyboard are disarmed immediately. Only a new, complete
  /// read of the same element can reuse the earlier response.
  private func retryInterruptedEditor(_ editor: EditorIdentity<AXUIElement>, readFailed: Bool = false) {
    interruptedEditor = editor
    interruption = Task { @MainActor [weak self] in
      // A detached field often returns on the next layout. If the app
      // stopped responding, make one delayed attempt before regular polling.
      for delay in readFailed ? [300] : [45, 110, 210, 410] {
        do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
        guard !Task.isCancelled, self?.recoveringEditor == true else { return }
        self?.refresh()
      }
      if !Task.isCancelled { self?.endInterruption() }
    }
  }
  var needsTranscriptCheck: () -> Bool = { false }
  var onTranscriptChange: (() -> Void)?

  private let configProvider: () -> AutospeakConfig
  private let privacy = PrivacyGuard()
  private struct Reading {
    let snapshot: FocusedComposerSnapshot
    let editor: EditorIdentity<AXUIElement>
    let focused: AXUIElement
    let anchor: ConversationAnchor
  }
  private var active: Reading?
  private var previous: FocusedComposerSnapshot? { active?.snapshot }
  private var activeFocusToken: UUID? { previous?.focusToken }
  private var timer: Timer?
  private lazy var refreshSchedule = RefreshSchedule { [weak self] in self?.updateFocus() }
  private lazy var desktopWatch = DesktopWatch(
    displays: { [weak self] in self?.currentDisplayDescriptors() ?? [] },
    changed: { [weak self] in self?.desktopChanged() })
  private var observer: AXObserver?
  private var observedElement: AXUIElement?
  private var observedWindow: AXUIElement?
  private var observedPID: pid_t?
  private var observedTranscript: TranscriptWatch?
  private let retryClock = ElapsedClock()
  private lazy var transcriptSchedule = TranscriptSchedule(shouldRefresh: { [weak self] in
    guard let self, self.activeFocusToken != nil else { return false }
    return self.needsTranscriptCheck()
  }) { [weak self] in
    guard let self else { return }
    self.onTranscriptChange?()
  }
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
    desktopWatch.start()
    for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(
        self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
    }
    scheduleRefresh()
  }

  // The same AX bounds can map to different pixels after a display change.
  // On a Space switch a panel can even outlive the window it was drawn over.
  private func desktopChanged() {
    timer?.invalidate()
    timer = nil
    refreshSchedule.cancel()
    detach()
    let prior = active
    clearCachedFocus()
    if let prior {
      if prior.snapshot.isEmpty, prior.snapshot.hasKeyboardFocus, !IsSecureEventInputEnabled() {
        retryInterruptedEditor(prior.editor)
      }
      // Revoke the panel and keyboard synchronously, even during verification.
      // Only the same editor with a newly verified page can recover the reply.
      onSnapshotChange?(nil)
    }
    scheduleRefresh()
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
    refreshSchedule.cancel()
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
    transcriptSchedule.reset()
    observedTranscript = nil
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
    observer = nil
    observedElement = nil
    observedWindow = nil
    observedPID = nil
  }

  func stop() {
    desktopWatch.stop()
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    timer?.invalidate()
    timer = nil
    refreshSchedule.cancel()
    detach()
    enhancedPID = nil
    nextEnhanceRetryAt = .distantPast
    clearCachedFocus()
  }

  func clearCachedFocus() {
    transcriptSchedule.reset()
    endInterruption()
    active = nil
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
    let config = configProvider()
    guard let active, active.snapshot.matchesComposer(snapshot),
          case .allow(let app) = privacy.evaluate(snapshot: snapshot, config: config),
          active.anchor.app == app,
          isCurrent(active.editor, focused: active.focused, bundleID: snapshot.bundleIdentifier, config: config)
    else { return nil }
    return ConversationAnchor(path: active.anchor.path, app: app, settings: config.conversation)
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
    transcriptSchedule.schedule()
  }

  func cancelTranscriptCheck() {
    transcriptSchedule.cancel()
  }

  /// Verifies that `snapshot` still maps to the exact focused `AXUIElement`, conversation metadata, geometry, and (optionally) exact draft state.
  func resolveVerifiedElement(for snapshot: FocusedComposerSnapshot, requireInlineTarget: Bool = true) -> AXUIElement? {
    guard let active, active.snapshot.focusToken == snapshot.focusToken,
          snapshot.hasKeyboardFocus, active.snapshot.hasKeyboardFocus,
          let live = try? AccessibilityRead.complete({ read(verifying: snapshot, limitFocusWait: false) }),
          live.editor == active.editor,
          live.snapshot.matchesFocusTarget(snapshot, allowInputReflow: !requireInlineTarget),
          !live.snapshot.isSecureField,
          !live.snapshot.isPrivateWindow,
          !IsSecureEventInputEnabled()
    else { return nil }
    if requireInlineTarget && !live.snapshot.canSuggestInline { return nil }
    return live.editor.field
  }

  func readLiveSnapshot() -> FocusedComposerSnapshot? {
    denied = false
    return try? AccessibilityRead.complete {
      if let live = read(verifying: previous) { return live.snapshot }
      // An empty editor can detach briefly. Only retry in a responding app.
      guard !denied, !AccessibilityRead.interrupted, let previous, previous.isEmpty, let active,
            previous.processID > 0, previous.processID == NSWorkspace.shared.frontmostApplication?.processIdentifier,
            let fresh = read(verifying: previous), fresh.editor == active.editor,
            fresh.snapshot.matchesComposer(previous) else { return nil }
      return fresh.snapshot
    }
  }

  nonisolated static func attr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AccessibilityRead.request({ AXUIElementCopyAttributeValue(element, key as CFString, &value) }) else {
      return nil
    }
    return value
  }

  static func element(_ object: CFTypeRef?) -> AXUIElement? {
    guard let object, CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
    return (object as! AXUIElement)
  }

  private static func attributes(_ node: AXUIElement, _ names: [String]) -> [Any]? {
    AccessibilityRead.attributes(node, names)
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

  private static let windowKeys = ["AXTitle", "AXDescription", "AXSubrole", "AXIdentifier", "AXDocument", "AXURL"]

  private func detectPrivateWindow(metadata: [Any], url: String?) -> Bool {
    let privateMarkers = ["private browsing", "incognito", "inprivate", "private window"]
    let candidates = metadata.compactMap { $0 as? String } + [url ?? ""]
    let combined = candidates.joined(separator: " ").lowercased()
    return privateMarkers.contains(where: { combined.contains($0) })
  }

  enum DocumentAddress: Equatable {
    case resolved(String?)
    case conflict
  }

  private static func address(of element: AXUIElement, config: AutospeakConfig) -> DocumentAddress {
    guard let values = attributes(element, ["AXDocument", "AXURL"]) else { return .conflict }
    return documentAddress(values[0], values[1], config: config)
  }

  nonisolated static func documentAddress(_ document: Any, _ url: Any, config: AutospeakConfig) -> DocumentAddress {
    func string(_ value: Any) -> String? {
      guard let text = (value as? URL)?.absoluteString ?? value as? String, !text.isEmpty else { return nil }
      return text
    }
    let primary = string(document)
    let secondary = string(url)
    // A native window may have no address. Conflicting addresses during
    // navigation must never look like that legitimate case.
    if let primary, let secondary, !primary.utf8.elementsEqual(secondary.utf8) {
      guard sameDocument(primary, secondary),
            PrivacyGuard().isWindowMetadataAllowed(windowTitle: "", browserURL: secondary,
                                                    isPrivateWindow: false, config: config) else { return .conflict }
    }
    return .resolved(primary ?? secondary)
  }

  // Browser attributes can differ in percent escaping or the final slash
  // of a chat route. Keep opaque IDs, the query and fragment case-sensitive.
  nonisolated static func sameDocument(_ lhs: String, _ rhs: String) -> Bool {
    if lhs.utf8.elementsEqual(rhs.utf8) { return true }
    guard let a = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: lhs),
          let b = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: rhs), a.host == b.host,
          let left = URLComponents(string: lhs), let right = URLComponents(string: rhs),
          left.percentEncodedQuery == right.percentEncodedQuery,
          left.percentEncodedFragment == right.percentEncodedFragment else { return false }
    let chatPath = a.segments.count >= 3 &&
      ((["instagram.com", "www.instagram.com"].contains(a.host) && a.segments.prefix(2) == ["direct", "t"]) ||
       ((a.host == "discord.com" || a.host.hasSuffix(".discord.com")) && a.segments.first == "channels"))
    func path(_ url: URLComponents) -> Substring {
      let path = url.path
      return chatPath && path.hasSuffix("/") ? path.dropLast() : path[...]
    }
    return path(left).utf8.elementsEqual(path(right).utf8)
  }

  // Collect the editor's structure in the same AX batches as its parent chain.
  // A selected bubble can lead to a preview, but can never be the editor itself.
  struct EditorPath {
    private(set) var role: String?
    private(set) var isBubble = false
    private(set) var transcriptIndex: Int?
    private(set) var inConversationList = false
    private var parentIdentifier: String?
    private var insideMessage = false

    mutating func visit(depth: Int, role: String?, identifier: String?) {
      if depth == 0 {
        self.role = role
        isBubble = identifier == "CKBalloonTextView"
      }
      if depth == 1 { parentIdentifier = identifier }
      if identifier == "TranscriptCollectionView", transcriptIndex == nil { transcriptIndex = depth }
      if identifier == "CKConversationListCollectionView" { inConversationList = true }
      if let identifier, !insideMessage { insideMessage = Self.isMessageRow(identifier) }
    }

    private static func isMessageRow(_ identifier: String) -> Bool {
      func digits(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
      }
      if identifier.hasPrefix("message-content-") {
        return digits(identifier.dropFirst("message-content-".count))
      }
      guard identifier.hasPrefix("chat-messages-") else { return false }
      let row = identifier.dropFirst("chat-messages-".count)
      guard let split = row.firstIndex(of: "-") else { return false }
      return digits(row[..<split]) && digits(row[row.index(after: split)...])
    }

    func allowsEditor(role: String, isMessages: Bool) -> Bool {
      guard !insideMessage, self.role == role, role == "AXTextField" || role == "AXTextArea" else { return false }
      return !isMessages || (parentIdentifier == "MessageEntryView" && transcriptIndex == nil && !isBubble && !inConversationList)
    }
  }

  struct WebDocument<Node: Equatable>: Equatable {
    let element: Node
    let url: String
  }

  // A host can reuse a field across conversations. Keyboard focus is separate
  // so moving from a preview to its own editor preserves the focus token.
  struct EditorIdentity<Node: Equatable>: Equatable {
    let application: Node
    let processID: pid_t
    let window: Node
    let windowID: UInt32
    let webArea: Node?
    let field: Node
    let parent: Node
    let role: String
    let windowTitle: String
    let url: String?
    var embedded: [WebDocument<Node>] = []

    func currentAddress(read: (Node) -> DocumentAddress) -> DocumentAddress {
      guard embedded.allSatisfy({ read($0.element) == .resolved($0.url) }) else { return .conflict }
      return read(webArea ?? window)
    }

    func readField<Value>(windowTitle: String, checking read: (Node) -> DocumentAddress,
                          _ value: (Node) -> Value) -> Value? {
      guard self.windowTitle == windowTitle, currentAddress(read: read) == .resolved(url) else { return nil }
      return value(field)
    }

    func matchesContext(parent: Node?, role: String?, windowTitle: String, url: String?) -> Bool {
      self.parent == parent && self.role == role && self.windowTitle == windowTitle && self.url == url
    }

    // A refresh can discover a new editor. A pending read or insertion can
    // only verify the exact target it started with, including keyboard focus.
    func focusToken(reusing previous: (editor: Self, token: UUID)?, focused: Node,
                    verifying expected: FocusedComposerSnapshot?) -> UUID? {
      guard let previous, previous.editor == self else { return expected == nil ? UUID() : nil }
      if let expected, expected.focusToken != previous.token || expected.hasKeyboardFocus != (focused == field) {
        return nil
      }
      return previous.token
    }
  }

  private struct DocumentContext {
    let url: String?
    let webArea: AXUIElement?
    let contentFrame: CGRect?
    let path: [AXUIElement]
    let editor: EditorPath
    var embedded: [WebDocument<AXUIElement>] = []
  }

  // A post or a different Direct thread can share the outer document's
  // host. Only the selected conversation may supply a message field.
  nonisolated static func allowsEmbeddedDocument(_ inner: String, in outer: String, config: AutospeakConfig) -> Bool {
    guard let origin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: outer),
          let frame = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: inner),
          frame.host == origin.host,
          PrivacyGuard().isWindowMetadataAllowed(windowTitle: "", browserURL: inner,
                                                  isPrivateWindow: false, config: config) else { return false }
    if origin.host == "www.instagram.com" || origin.host == "instagram.com" ||
       origin.host == "discord.com" || origin.host.hasSuffix(".discord.com") {
      return sameDocument(inner, outer)
    }
    return true
  }

  /// Bind the URL and viewport to the same outermost web area.
  private func resolveTopLevelDocument(
    from field: AXUIElement,
    window: AXUIElement,
    windowBounds: CGRect,
    windowAddress: (document: Any, url: Any),
    isMessages: Bool,
    config: AutospeakConfig
  ) -> DocumentContext? {
    var webAreas: [WebDocument<AXUIElement>] = []
    var path: [AXUIElement] = []
    var editor = EditorPath()
    var ancestor: AXUIElement? = field
    var reachedWindow = false
    let keys = ["AXRole", "AXParent", isMessages ? "AXIdentifier" : "AXDOMIdentifier"]
    for depth in 0..<64 {
      guard let e = ancestor else { break }
      path.append(e)
      guard let values = Self.attributes(e, keys) else { break }
      let role = values[0] as? String
      editor.visit(depth: depth, role: role, identifier: values[2] as? String)
      if role == "AXWebArea" {
        guard case .resolved(let url?) = Self.address(of: e, config: config) else { return nil }
        webAreas.append(.init(element: e, url: url))
      }
      if CFEqual(e, window) {
        reachedWindow = true
        break
      }
      ancestor = Self.element(values[1] as CFTypeRef)
    }
    guard reachedWindow else { return nil }

    guard let outermost = webAreas.popLast() else {
      guard case .resolved(let url) = Self.documentAddress(windowAddress.document, windowAddress.url, config: config)
      else { return nil }
      return .init(url: url, webArea: nil, contentFrame: nil, path: path, editor: editor)
    }
    guard PrivacyGuard.canonicalHTTPSOriginAndSegments(from: outermost.url) != nil,
          webAreas.allSatisfy({ Self.allowsEmbeddedDocument($0.url, in: outermost.url, config: config) }) else { return nil }
    let webFrame = frame(outermost.element)?.intersection(windowBounds)
    let validWebFrame = webFrame.flatMap { (!$0.isNull && $0.width >= 40 && $0.height >= 40) ? $0 : nil }
    return .init(url: outermost.url, webArea: outermost.element, contentFrame: validWebFrame,
                 path: path, editor: editor, embedded: webAreas)
  }

  // Discord and Instagram expose structural characters in their empty editors.
  // Verify the single empty line's structure before treating either representation as blank.
  nonisolated static func isEmptyEditor<Node>(
    _ field: Node, bundleID: String, url: String?, role: String, count: Int?, placeholder: String?,
    attribute: (Node, String) -> Any?
  ) -> Bool {
    guard role == "AXTextField" || role == "AXTextArea" else { return false }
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

  private static func focusedElements(in app: AXUIElement) -> (element: AXUIElement, window: AXUIElement)? {
    guard let focus = attributes(app, ["AXFocusedUIElement", "AXFocusedWindow"]),
          let focused = element(focus[0] as CFTypeRef),
          let window = element(focus[1] as CFTypeRef) else { return nil }
    return (focused, window)
  }

  // The original focus can be a navigation item when the editor is a preview.
  // An inactive app can still report its last focused window and control.
  nonisolated static func focusIsCurrent<Node: Equatable>(
    application: Node, focused: Node, window: Node,
    readFocus: (Node) -> (element: Node, window: Node)?, readApplication: () -> Node?
  ) -> Bool {
    guard let current = readFocus(application),
          current.element == focused, current.window == window else { return false }
    return readApplication() == application
  }

  // A single window read covers title exclusions, private window markers
  // and the native address. Browser fields also need their web areas checked.
  private func currentWindow(_ editor: EditorIdentity<AXUIElement>, config: AutospeakConfig)
    -> (title: String, address: DocumentAddress)? {
    guard let values = Self.attributes(editor.window, Self.windowKeys) else { return nil }
    guard !detectPrivateWindow(metadata: values, url: editor.url) else { privacyBoundary(); return nil }
    return (values[0] as? String ?? "", Self.documentAddress(values[4], values[5], config: config))
  }

  // AX focus notifications can lag behind a window or route switch. Recheck
  // the original focus and the editor's immediate context without walking the
  // tree again or reading any text from the field.
  private func isCurrent(_ editor: EditorIdentity<AXUIElement>, focused: AXUIElement, bundleID: String,
                         config: AutospeakConfig) -> Bool {
    guard !IsSecureEventInputEnabled() else { privacyBoundary(); return false }
    guard let field = Self.attributes(editor.field, ["AXParent", "AXRole", "AXSubrole"]),
          let parent = Self.element(field[0] as CFTypeRef),
          let window = currentWindow(editor, config: config) else { return false }
    if field[2] as? String == "AXSecureTextField" { privacyBoundary(); return false }
    guard field[2] as? String != "AXSearchField" else { return false }
    let address = editor.currentAddress { node in
      node == editor.window ? window.address : Self.address(of: node, config: config)
    }
    guard case .resolved(let url) = address,
          editor.matchesContext(parent: parent, role: field[1] as? String,
                                windowTitle: window.title, url: url),
          Self.focusIsCurrent(application: editor.application, focused: focused, window: editor.window,
                              readFocus: { Self.focusedElements(in: $0) },
                              readApplication: { Self.element(Self.attr(AXUIElementCreateSystemWide(), "AXFocusedApplication")) }),
          let foreground = NSWorkspace.shared.frontmostApplication,
          Self.matchesFocusedProcess(workspacePID: foreground.processIdentifier, focusedPID: editor.processID,
                                     bundleID: bundleID, focusedBundleID: foreground.bundleIdentifier) else { return false }
    guard !IsSecureEventInputEnabled() else { privacyBoundary(); return false }
    return true
  }

  /// Messages exposes the selected bubble as a text area too. Look alongside the
  /// transcript for the actual editor without reading or focusing the bubble.
  nonisolated static func messagesPreview<Node>(
    path: [Node], transcriptIndex: Int? = nil, attribute: (Node, String) -> Any?
  ) -> Node? {
    guard let index = transcriptIndex ?? path.firstIndex(where: { attribute($0, "AXIdentifier") as? String == "TranscriptCollectionView" }),
          path.indices.contains(index),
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
  private func previewComposer(root: AXUIElement, editor: EditorPath, role: String, path: [AXUIElement],
                               url: String?, bounds: CGRect, bundleID: String, config: AutospeakConfig) -> AXUIElement? {
    let isNavigation = ["AXCheckBox", "AXLink", "AXRow", "AXButton", "AXGroup", "AXCell"].contains(role)
    if bundleID.lowercased() == "com.apple.mobilesms" {
      guard config.enabledApps.contains(.messages), isNavigation || (role == "AXTextArea" && editor.isBubble) else { return nil }
      if let index = editor.transcriptIndex {
        return Self.messagesPreview(path: path, transcriptIndex: index, attribute: Self.attr)
      }
      guard isNavigation, editor.inConversationList else { return nil }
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
      guard AccessibilityRead.request({
        AXUIElementCopyElementAtPosition(root, Float(bounds.minX + bounds.width * 0.61),
                                         Float(bounds.maxY - offset), &hit)
      }) else { continue }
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
      guard !AccessibilityRead.interrupted, let input = AXValueCreate(.cfRange, &range),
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

  private func read(verifying expected: FocusedComposerSnapshot? = nil, limitFocusWait: Bool = true) -> Reading? {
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
    let system = AXUIElementCreateSystemWide()
    guard let root = Self.element(Self.attr(system, "AXFocusedApplication"))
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
    func probe<Value>(_ operation: () -> Value?) -> Value? {
      AccessibilityRead.focusProbe(limited: limitFocusWait, setTimeout: {
        AXUIElementSetMessagingTimeout(root, $0)
      }, read: operation)
    }
    let lowerID = id.lowercased()
    let isElectronApp = lowerID.contains("discord")
    let isChromiumBrowser = ["chrome", "brave", "edgemac", "thebrowser.browser", "chromium"].contains(where: lowerID.contains)
    if (isElectronApp || isChromiumBrowser), enhancedPID != pid, retryClock.now >= nextEnhanceRetryAt {
      let focused = probe { Self.element(Self.attr(root, "AXFocusedUIElement")) }
      guard !AccessibilityRead.interrupted else { return nil }
      if focused != nil {
        enhancedPID = pid
      } else if isElectronApp {
        if AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
          enhancedPID = pid
        } else {
          nextEnhanceRetryAt = retryClock.now.addingTimeInterval(2.0)
        }
      } else {
        // Only enable AXEnhancedUserInterface on Chromium browsers if the focused element isn't already exposed.
        if AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success {
          enhancedPID = pid
        } else {
          nextEnhanceRetryAt = retryClock.now.addingTimeInterval(2.0)
        }
      }
    }

    guard let (focused, window) = probe({ Self.focusedElements(in: root) }),
          let metadata = Self.attributes(window, Self.windowKeys + ["AXFrame"]),
          let bounds = Self.rect(metadata[6] as CFTypeRef) ?? frame(window)
    else {
      RuntimeDiagnostics.record("Focus", "Waiting for a visible composer")
      return nil
    }

    let windowTitle = metadata[0] as? String ?? ""
    let windowAddress = (document: metadata[4], url: metadata[5])
    let isBrowser = config.enabledBrowserBundleIDs.contains(where: { $0.lowercased() == id.lowercased() })
    var field = focused
    let isMessages = lowerID == "com.apple.mobilesms"
    // Require a completed ancestry walk binding the focused field to the focused window.
    guard var docResult = resolveTopLevelDocument(from: focused, window: window, windowBounds: bounds,
                                                windowAddress: windowAddress, isMessages: isMessages, config: config),
          let focusedRole = docResult.editor.role else {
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
    if let preview = previewComposer(root: root, editor: docResult.editor, role: focusedRole, path: docResult.path,
                                     url: url, bounds: docResult.contentFrame ?? bounds,
                                     bundleID: id, config: config) {
      guard let document = resolveTopLevelDocument(from: preview, window: window, windowBounds: bounds,
                                                  windowAddress: windowAddress, isMessages: isMessages, config: config),
            document.webArea == docResult.webArea, document.url == url,
            document.embedded == docResult.embedded,
            document.contentFrame == docResult.contentFrame else { return nil }
      field = preview
      docResult = document
    }
    guard docResult.path.count > 1,
          let info = Self.attributes(field, ["AXRole", "AXSubrole", "AXDescription", "AXTitle", "AXPlaceholderValue", "AXFrame", "AXParent"]),
          let parent = Self.element(info[6] as CFTypeRef), CFEqual(parent, docResult.path[1]),
          let box = Self.rect(info[5] as CFTypeRef) ?? frame(field) else { return nil }
    let hasKeyboardFocus = CFEqual(field, focused)

    // Evaluate FULL eligibility BEFORE reading AXNumberOfCharacters or AXValue.
    let role = info[0] as? String ?? ""
    let subrole = info[1] as? String
    let rawDescription = info[2] as? String
    let fieldTitle = info[3] as? String
    let axDescription = [rawDescription, fieldTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    let placeholder = info[4] as? String
    let secure =
      IsSecureEventInputEnabled() || role == "AXSecureTextField" || subrole == "AXSecureTextField"
    guard docResult.editor.allowsEditor(role: role, isMessages: isMessages),
          case .allow(let chatApp) = privacy.evaluateEligibility(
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

    let editor = EditorIdentity(application: root, processID: pid, window: window, windowID: windowID, webArea: docResult.webArea,
                                field: field, parent: parent, role: role, windowTitle: windowTitle, url: url,
                                embedded: docResult.embedded)
    // A revalidation must never inspect the draft in a newly selected chat.
    guard let token = editor.focusToken(reusing: active.map { ($0.editor, $0.snapshot.focusToken) },
                                        focused: focused, verifying: expected) else { return nil }

    // The ancestry walk and WindowServer lookup can outlast a focus change.
    guard let current = Self.focusedElements(in: root), CFEqual(current.element, focused), CFEqual(current.window, window),
          let foreground = NSWorkspace.shared.frontmostApplication,
          Self.matchesFocusedProcess(workspacePID: foreground.processIdentifier, focusedPID: pid,
                                     bundleID: id, focusedBundleID: foreground.bundleIdentifier) else { return nil }
    guard !IsSecureEventInputEnabled() else { privacyBoundary(); return nil }

    // Navigation can reuse the same field while its address changes.
    // Check immediately before reading any text and again after the read.
    let readDraft = hasKeyboardFocus && config.conversation.continueWhileTyping
    guard let fresh = currentWindow(editor, config: config),
          let (empty, draft) = editor.readField(windowTitle: fresh.title, checking: { node in
      node == window ? fresh.address : Self.address(of: node, config: config)
    }, { field in
      let state = editorState(field, readDraft: readDraft)
      let empty = Self.isEmptyEditor(field, bundleID: id, url: url, role: role, count: state.count,
                                     placeholder: placeholder, attribute: Self.attr)
      let draft = !empty && readDraft ? verifiedDraft(field, state: state, app: chatApp, box: box) : nil
      return (empty, draft)
    }) else { return nil }
    let caret = empty ? caretBounds(field, at: 0, inside: box) : draft?.caret

    guard isCurrent(editor, focused: focused, bundleID: id, config: config) else { return nil }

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
    return Reading(snapshot: snapshot, editor: editor, focused: focused,
                   anchor: ConversationAnchor(path: docResult.path, app: chatApp, settings: config.conversation))
  }

  @MainActor final class DesktopWatch: NSObject {
    private let system: NotificationCenter
    private let workspace: NotificationCenter
    private let displays: () -> [DisplayDescriptor]
    private let changed: () -> Void
    private var layout: [DisplayDescriptor]?

    init(system: NotificationCenter = .default,
         workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
         displays: @escaping () -> [DisplayDescriptor], changed: @escaping () -> Void) {
      self.system = system
      self.workspace = workspace
      self.displays = displays
      self.changed = changed
    }

    func start() {
      guard layout == nil else { return }
      layout = displays()
      system.addObserver(self, selector: #selector(screenChanged(_:)),
                         name: NSApplication.didChangeScreenParametersNotification, object: nil)
      workspace.addObserver(self, selector: #selector(spaceChanged(_:)),
                            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    func stop() {
      guard layout != nil else { return }
      layout = nil
      system.removeObserver(self)
      workspace.removeObserver(self)
    }

    @objc private func screenChanged(_ notification: Notification) {
      guard let layout else { return }
      let current = displays()
      guard current != layout else { return }
      self.layout = current
      changed()
    }

    @objc private func spaceChanged(_ notification: Notification) {
      guard layout != nil else { return }
      layout = displays()
      changed()
    }
  }

  // An edit often produces simultaneous selection, value and layout notifications.
  // Collapse the burst before asking the host for the full focus ancestry.
  @MainActor final class RefreshSchedule {
    typealias Action = @MainActor () -> Void
    typealias Enqueue = @MainActor (Duration, @escaping Action) -> Action

    private let enqueue: Enqueue
    private let shouldRefresh: @MainActor () -> Bool
    private let read: Action
    private var scheduledID: UUID?
    private var cancelScheduled: Action?
    private var generation: UInt = 0

    init(enqueue: @escaping Enqueue = { delay, action in
      let task = Task { @MainActor in
        do { try await Task.sleep(for: delay) } catch { return }
        guard !Task.isCancelled else { return }
        action()
      }
      return { task.cancel() }
    }, shouldRefresh: @escaping @MainActor () -> Bool = { true }, read: @escaping Action) {
      self.enqueue = enqueue
      self.shouldRefresh = shouldRefresh
      self.read = read
    }

    func cancel() {
      generation &+= 1
      let cancel = cancelScheduled
      scheduledID = nil
      cancelScheduled = nil
      cancel?()
    }

    func refresh() {
      // Consume only work queued before this read. Events received during the
      // read must be free to queue another refresh, even if the read is slow.
      cancel()
      read()
    }

    // A synchronous AX call can process workspace notifications. If a switch
    // or newer read intervened, leave its observer, timer and pending work alone.
    func probe<Value>(_ operation: () throws -> Value?) -> (value: Value?, failed: Bool)? {
      let started = generation
      do {
        let value = try operation()
        return started == generation ? (value, false) : nil
      } catch {
        guard started == generation else { return nil }
        cancel()
        return (nil, true)
      }
    }

    func schedule(after delay: @autoclosure () -> Duration = .milliseconds(8)) {
      guard scheduledID == nil, shouldRefresh() else { return }
      let id = UUID()
      scheduledID = id
      cancelScheduled = enqueue(delay()) { [weak self] in
        guard let self, self.scheduledID == id else { return }
        self.scheduledID = nil
        self.cancelScheduled = nil
        if self.shouldRefresh() { self.refresh() }
      }
    }
  }

  @MainActor final class TranscriptSchedule {
    private let enqueue: RefreshSchedule.Enqueue?
    private let now: @MainActor () -> Duration
    private let shouldRefresh: @MainActor () -> Bool
    private let read: RefreshSchedule.Action
    private lazy var refresh: RefreshSchedule = {
      let read: RefreshSchedule.Action = { [weak self] in self?.deliver() }
      if let enqueue { return RefreshSchedule(enqueue: enqueue, read: read) }
      return RefreshSchedule(read: read)
    }()
    private var generation = UUID()
    private var initialChecks = 0
    private var nextCheck: Duration = .zero

    init(enqueue: RefreshSchedule.Enqueue? = nil, now: (@MainActor () -> Duration)? = nil,
         shouldRefresh: @escaping @MainActor () -> Bool, read: @escaping RefreshSchedule.Action) {
      self.enqueue = enqueue
      let origin = ContinuousClock.now
      self.now = now ?? { origin.duration(to: .now) }
      self.shouldRefresh = shouldRefresh
      self.read = read
    }

    func schedule() {
      let generation = self.generation
      guard shouldRefresh(), self.generation == generation else { return }
      let minimum: Duration = initialChecks == 0 ? .milliseconds(16) : .milliseconds(50)
      refresh.schedule(after: max(minimum, nextCheck - now()))
    }

    private func deliver() {
      let generation = self.generation
      guard shouldRefresh(), self.generation == generation else { return }
      initialChecks = min(2, initialChecks + 1)
      nextCheck = now() + (initialChecks == 1 ? .milliseconds(100) : .milliseconds(400))
      read()
      // Even a single notification can precede the text it announces.
      // Check once more after layout unless a newer read already did so.
      if self.generation == generation, initialChecks == 1 { schedule() }
    }

    func cancel() {
      generation = UUID()
      refresh.cancel()
    }

    func reset() {
      cancel()
      initialChecks = 0
      nextCheck = .zero
    }
  }

  private func scheduleRefresh() {
    refreshSchedule.schedule()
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
    refreshSchedule.refresh()
  }

  private func updateFocus() {
    timer?.invalidate()
    timer = nil
    let foreground = NSWorkspace.shared.frontmostApplication
    let supported = foreground?.bundleIdentifier.map { privacy.isSupportedBundle($0, config: configProvider()) } == true
    denied = false
    guard let (result, readFailed) = refreshSchedule.probe({
      supported ? try AccessibilityRead.complete({ read() }) : nil
    }) else { return }
    let old = previous
    if let result {
      endInterruption(returningTo: result.editor)
      active = result
      observe(pid: result.snapshot.processID, field: result.editor.field, window: result.editor.window)
    } else {
      if !supported || denied {
        endInterruption()
      } else if let previous, previous.isEmpty, previous.hasKeyboardFocus,
                let active, let foreground, previous.bundleIdentifier == foreground.bundleIdentifier,
                previous.processID == foreground.processIdentifier || foreground.processIdentifier == -1 {
        retryInterruptedEditor(active.editor, readFailed: readFailed)
      } else if readFailed {
        endInterruption()
      }
      // Registering another observer also contacts the busy host. Wait
      // for a successful read before subscribing again.
      // Stay subscribed to focus changes in an enabled app even on a non-chat tab.
      // No timers, AX reads or event taps are needed in other applications.
      if supported, !readFailed, let pid = foreground?.processIdentifier, pid > 0 {
        observe(pid: pid, field: nil, window: nil)
      } else {
        detach()
      }
      active = nil
    }
    if supported {
      // Some hosts omit AX notifications, especially during an Electron route transition.
      let delay: TimeInterval
      if readFailed { delay = 1 }
      else if observer == nil { delay = 0.25 }
      else { delay = result == nil ? 2 : 1 }
      timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.refresh() }
      }
      timer?.tolerance = delay * 0.1
    }
    let next = result?.snapshot
    if next?.matchesComposer(old) == true {
      onStableFocus?()
    } else if next != old {
      // A route change can reuse both the AX observer and the field. Edits
      // within one composer still share the transcript rate limit.
      if next?.focusToken != old?.focusToken { transcriptSchedule.reset() }
      else { transcriptSchedule.cancel() }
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
