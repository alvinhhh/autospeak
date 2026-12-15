import AppKit
import ApplicationServices
import AutospeakCore
import Carbon

@MainActor final class AccessibilityTracker: NSObject {
  var onSnapshotChange: ((FocusedComposerSnapshot?) -> Void)?
  var onWindowMovedOrScrolled: (() -> Void)?

  private let configProvider: () -> AutospeakConfig
  private let privacy = PrivacyGuard()
  private var previous: FocusedComposerSnapshot?
  private var activeElement: AXUIElement?
  private var activeFocusToken: UUID?
  private var timer: Timer?
  private var observer: AXObserver?
  private var observedElement: AXUIElement?
  private var observedWindow: AXUIElement?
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
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(refresh), name: NSWorkspace.didActivateApplicationNotification,
      object: nil)
    timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
    refresh()
  }

  private func detach() {
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
    observer = nil
    observedElement = nil
    observedWindow = nil
  }

  func stop() {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    timer?.invalidate()
    timer = nil
    detach()
    enhancedPID = nil
    nextEnhanceRetryAt = .distantPast
    clearCachedFocus()
  }

  func clearCachedFocus() {
    previous = nil
    activeElement = nil
    activeFocusToken = nil
  }

  /// Verifies that `snapshot` still maps to the exact focused `AXUIElement`, conversation metadata, geometry, and (optionally) empty state.
  func resolveVerifiedElement(for snapshot: FocusedComposerSnapshot, requireEmpty: Bool = true) -> AXUIElement? {
    guard let expectedElement = activeElement,
          activeFocusToken == snapshot.focusToken,
          let (live, currentField, _) = read(),
          CFEqual(currentField, expectedElement),
          live.matchesFocusTarget(snapshot, allowInputReflow: !requireEmpty),
          !live.isSecureField,
          !live.isPrivateWindow,
          !IsSecureEventInputEnabled()
    else { return nil }
    if requireEmpty && !live.isEmpty { return nil }
    return currentField
  }

  func readLiveSnapshot() -> FocusedComposerSnapshot? {
    read()?.0
  }

  static func attr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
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

  private func frame(_ e: AXUIElement) -> CGRect? {
    var p = CGPoint.zero
    var s = CGSize.zero
    guard let a = Self.attr(e, "AXPosition"), let b = Self.attr(e, "AXSize"),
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
    let rows =
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
      as? [[String: Any]] ?? []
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

  private func detectPrivateWindow(window: AXUIElement, windowTitle: String, url: String?) -> Bool {
    let privateMarkers = ["private browsing", "incognito", "inprivate", "private window"]
    let candidates: [String] = [
      windowTitle,
      url ?? "",
      Self.attr(window, "AXDescription") as? String ?? "",
      Self.attr(window, "AXSubrole") as? String ?? "",
      Self.attr(window, "AXIdentifier") as? String ?? ""
    ]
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
    windowBounds: CGRect
  ) -> (reachedWindow: Bool, url: String?, contentFrame: CGRect?) {
    var webAreas: [(element: AXUIElement, url: String?)] = []
    var ancestor: AXUIElement? = field
    var reachedWindow = false
    for _ in 0..<64 {
      guard let e = ancestor else { break }
      if Self.attr(e, "AXRole") as? String == "AXWebArea" {
        webAreas.append((e, Self.documentURL(e)))
      }
      if CFEqual(e, window) {
        reachedWindow = true
        break
      }
      ancestor = Self.element(Self.attr(e, "AXParent"))
    }
    guard reachedWindow else { return (false, nil, nil) }

    // Bind URL and viewport strictly to the SAME outermost AXWebArea (never mix inner URL with outer viewport).
    guard let outermost = webAreas.last else {
      return (true, Self.documentURL(window), nil)
    }
    guard let outerURL = outermost.url,
          let outerOrigin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: outerURL)
    else {
      return (false, nil, nil)
    }
    // Reject if the focused element lives inside a nested iframe with a different or unverifiable origin.
    if webAreas.count > 1 {
      for inner in webAreas.dropLast() {
        guard let innerURL = inner.url,
              let innerOrigin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: innerURL),
              innerOrigin.host == outerOrigin.host
        else {
          return (false, nil, nil)
        }
      }
    }
    let webFrame = frame(outermost.element)?.intersection(windowBounds)
    let validWebFrame = webFrame.flatMap { (!$0.isNull && $0.width >= 40 && $0.height >= 40) ? $0 : nil }
    return (true, outerURL, validWebFrame)
  }

  // Discord and Instagram expose structural characters in their empty editors.
  // Verify the single empty line's structure before treating either representation as blank.
  nonisolated static func isEmptyEditor<Node>(
    _ field: Node, bundleID: String, url: String?, role: String,
    attribute: (Node, String) -> Any?
  ) -> Bool {
    let count = attribute(field, "AXNumberOfCharacters") as? Int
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
        !(attribute(field, "AXPlaceholderValue") as? String ?? "").isEmpty
    }
    guard count == 2,
          ["com.hnc.discord", "com.hnc.discordcanary", "com.hnc.discordptb"].contains(bundleID.lowercased()),
          origin.host == "discord.com", origin.segments.first == "channels",
          attribute(field, "AXValue") as? String == "\u{feff}\n",
          leaves.count == 1, attribute(leaves[0], "AXRole") as? String == "AXStaticText",
          attribute(leaves[0], "AXValue") as? String == "\u{feff}"
    else { return false }
    return true
  }

  nonisolated static func matchesFocusedProcess(workspacePID: pid_t, focusedPID: pid_t, bundleID: String, focusedBundleID: String?) -> Bool {
    focusedPID > 0 && (workspacePID == -1 || workspacePID == focusedPID) && focusedBundleID == bundleID
  }

  func read() -> (FocusedComposerSnapshot, AXUIElement, AXUIElement)? {
    let config = configProvider()
    guard AXIsProcessTrusted() else { return nil }
    guard !IsSecureEventInputEnabled() else {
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
      RuntimeDiagnostics.record("Focus", "Unable to identify the focused application. Refocus the chat.", issue: true)
      return nil
    }
    var pid: pid_t = 0
    guard AXUIElementGetPid(root, &pid) == .success, Self.matchesFocusedProcess(
            workspacePID: app.processIdentifier, focusedPID: pid, bundleID: id,
            focusedBundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    else {
      RuntimeDiagnostics.record("Focus", "Unable to confirm the foreground process. Refocus the chat.", issue: true)
      return nil
    }
    // Electron apps (Discord) MUST ONLY use AXManualAccessibility — setting AXEnhancedUserInterface
    // puts Electron/Slate.js into macOS VoiceOver mode which breaks Backspace in Discord's composer!
    let lowerID = id.lowercased()
    let isElectronApp = lowerID.contains("discord")
    let isChromiumBrowser = ["chrome", "brave", "edgemac", "thebrowser.browser", "chromium"].contains(where: lowerID.contains)
    if (isElectronApp || isChromiumBrowser), enhancedPID != pid, Date() >= nextEnhanceRetryAt {
      if isElectronApp {
        if AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
          enhancedPID = pid
        } else {
          nextEnhanceRetryAt = Date().addingTimeInterval(2.0)
        }
      } else {
        // Only enable AXEnhancedUserInterface on Chromium browsers if the focused element isn't already exposed.
        if Self.element(Self.attr(root, "AXFocusedUIElement")) != nil {
          enhancedPID = pid
        } else if AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success {
          enhancedPID = pid
        } else {
          nextEnhanceRetryAt = Date().addingTimeInterval(2.0)
        }
      }
    }

    guard let field = Self.element(Self.attr(root, "AXFocusedUIElement")),
          let window = Self.element(Self.attr(root, "AXFocusedWindow")),
          let box = frame(field),
          let bounds = frame(window)
    else {
      RuntimeDiagnostics.record("Focus", "Focus a visible composer in the chat window.", issue: true)
      return nil
    }

    let windowTitle = Self.attr(window, "AXTitle") as? String ?? ""
    let isBrowser = config.enabledBrowserBundleIDs.contains(where: { $0.lowercased() == id.lowercased() })
    let docResult = resolveTopLevelDocument(from: field, window: window, windowBounds: bounds)
    // Require a completed ancestry walk binding the focused field to the focused window.
    guard docResult.reachedWindow else {
      RuntimeDiagnostics.record("Focus", "Unable to verify the focused window. Refocus the composer.", issue: true)
      return nil
    }
    let url = docResult.url
    let isPrivate = detectPrivateWindow(window: window, windowTitle: windowTitle, url: url)

    // Evaluate FULL eligibility BEFORE reading AXNumberOfCharacters or AXValue.
    let role = Self.attr(field, "AXRole") as? String ?? ""
    let subrole = Self.attr(field, "AXSubrole") as? String
    let rawDescription = Self.attr(field, "AXDescription") as? String
    let fieldTitle = Self.attr(field, "AXTitle") as? String
    let axDescription = [rawDescription, fieldTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    let placeholder = Self.attr(field, "AXPlaceholderValue") as? String
    let secure =
      IsSecureEventInputEnabled() || role == "AXSecureTextField" || subrole == "AXSecureTextField"
    guard case .allow = privacy.evaluateEligibility(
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
      RuntimeDiagnostics.record("Focus", "Focus an eligible chat composer in a regular window.", issue: true)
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
    let empty = Self.isEmptyEditor(field, bundleID: id, url: url, role: role, attribute: Self.attr)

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

    var range = CFRange(location: 0, length: 0)
    var out: CFTypeRef?
    var caret = CGRect.zero
    let hasCaret =
      AXUIElementCopyParameterizedAttributeValue(
        field, "AXBoundsForRange" as CFString, AXValueCreate(.cfRange, &range)!, &out) == .success
      && out.map {
        CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetValue($0 as! AXValue, .cgRect, &caret)
      } == true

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
      caretFrameAX: hasCaret && caret.height > 0 && box.contains(caret) ? caret : nil,
      axRole: role,
      axSubrole: subrole,
      axDescription: axDescription.isEmpty ? nil : axDescription,
      isSecureField: false,
      isPrivateWindow: isPrivate,
      isEmpty: empty,
      placeholderValue: placeholder,
      processID: pid
    )
    RuntimeDiagnostics.record("Focus", empty ? "Verified empty composer" : "Composer contains a draft or has unknown length")
    return (snapshot, field, window)
  }

  @objc private func refresh() {
    let result = read()
    if let (s, field, window) = result {
      activeElement = field
      activeFocusToken = s.focusToken
      if observedElement != field || observedWindow != window {
        detach()
        var newObserver: AXObserver?
        if AXObserverCreate(
          s.processID,
          { _, _, _, context in
            guard let context else { return }
            let tracker = Unmanaged<AccessibilityTracker>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { tracker.refresh() }
          }, &newObserver) == .success, let newObserver
        {
          observer = newObserver
          observedElement = field
          observedWindow = window
          for (target, names) in [
            (AXUIElementCreateApplication(s.processID), ["AXFocusedUIElementChanged"]),
            (field, ["AXValueChanged", "AXSelectedTextChanged", "AXMoved", "AXResized"]),
            (window, ["AXMoved", "AXResized"]),
          ] {
            for name in names {
              AXObserverAddNotification(
                newObserver, target, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            }
          }
          CFRunLoopAddSource(
            CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
        }
      }
    } else {
      detach()
      activeElement = nil
      activeFocusToken = nil
    }
    let next = result?.0
    if next?.matchesComposer(previous) == true { return }
    if next != previous {
      if previous?.windowFrameAX != next?.windowFrameAX
        || previous?.inputFrameAX != next?.inputFrameAX
      {
        onWindowMovedOrScrolled?()
      }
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
