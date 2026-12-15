import ApplicationServices
import AutospeakCore
import CryptoKit
import Foundation

/// Immutable references to the ancestry already verified by AccessibilityTracker.
/// Reading the transcript does not require the main thread or keyboard event loop.
struct ConversationAnchor: @unchecked Sendable {
  let path: [AXUIElement] // composer first, focused window last
  let app: SupportedChatApp
  let settings: ConversationPreferences
}

struct ConversationRead {
  let page: ConversationPage?
  let pane: CGRect?
  var watch: TranscriptWatch?
}

/// Only a list located inside the verified conversation pane can be observed.
struct TranscriptWatch: @unchecked Sendable {
  let element: AXUIElement
}

private struct Node {
  let element: AXUIElement
  let role: String
  let subrole: String
  let identifier: String
  let frame: CGRect
  let children: [AXUIElement]
  let extra: String

  init(_ element: AXUIElement) {
    self.init(element, reading: nil)
  }

  private static let locationKeys = ["AXRole", "AXSubrole", "AXDOMIdentifier", "AXIdentifier", "AXFrame", "AXChildren"]

  init(_ element: AXUIElement, reading attribute: String?) {
    self.element = element
    // Only request an extra attribute inside an already identified container.
    let keys = attribute.map { Self.locationKeys + [$0] } ?? Self.locationKeys
    var result: CFArray?
    AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &result)
    let attributes = result as? [Any] ?? []
    func at(_ index: Int) -> Any? { attributes.indices.contains(index) ? attributes[index] : nil }
    role = at(0) as? String ?? ""
    subrole = at(1) as? String ?? ""
    identifier = at(2) as? String ?? at(3) as? String ?? ""
    var rect = CGRect.zero
    if let value = at(4) as CFTypeRef?, CFGetTypeID(value) == AXValueGetTypeID() {
      _ = AXValueGetValue(value as! AXValue, .cgRect, &rect)
    }
    frame = rect
    children = at(5) as? [AXUIElement] ?? []
    extra = at(6) as? String ?? ""
  }

  func string(_ key: String) -> String {
    AccessibilityTracker.attr(element, key) as? String ?? ""
  }

  var isContainer: Bool { ["AXGroup", "AXList", "AXScrollArea", "AXTable", "AXRow"].contains(role) }

  func text(depth: Int = 5) -> String {
    guard depth > 0, !Task.isCancelled else { return "" }
    switch role {
    case "AXStaticText": return string("AXValue")
    case "AXImage": return string("AXDescription")
    case "AXLink", "AXGroup", "AXHeading":
      return children.prefix(32).map { Node($0).text(depth: depth - 1) }
        .filter { !$0.isEmpty }.joined(separator: " ")
    default: return ""
    }
  }
}

/// Compare the actual message list, including edits that preserve all row IDs.
/// Only the list's own range is requested. A document range could include other chats.
private struct TranscriptRevision: @unchecked Sendable {
  let element: AXUIElement
  let children: [AXUIElement]
  let digest: SHA256.Digest

  private static func content(_ list: AXUIElement) -> String? {
    var range: CFTypeRef?
    var value: CFTypeRef?
    guard !Task.isCancelled,
          AXUIElementCopyParameterizedAttributeValue(list, "AXTextMarkerRangeForUIElement" as CFString,
                                                      list, &range) == .success,
          let range, CFGetTypeID(range) == AXTextMarkerRangeGetTypeID(),
          AXUIElementCopyParameterizedAttributeValue(list, "AXStringForTextMarkerRange" as CFString,
                                                      range, &value) == .success,
          let string = value as? String, !string.isEmpty, string.utf8.count <= 2_097_152 else { return nil }
    return string
  }

  init?(_ list: Node, messages: [ChatMessage]) {
    guard let text = Self.content(list.element),
          ConversationReader.coversMessages(text, messages: messages) else { return nil }
    element = list.element
    children = list.children
    digest = SHA256.hash(data: Data(text.utf8))
  }

  func matches(_ list: Node) -> Bool {
    guard CFEqual(element, list.element), children.count == list.children.count,
          zip(children, list.children).allSatisfy({ CFEqual($0, $1) }),
          let text = Self.content(list.element) else { return false }
    return SHA256.hash(data: Data(text.utf8)) == digest
  }
}

struct ConversationReader: Sendable {
  private let anchor: ConversationAnchor
  // Page verification can outlive the draft which initiated the read.
  private let inputFrame: CGRect
  private let windowFrame: CGRect
  private let contentFrame: CGRect?
  private let browserURL: String?
  private let dates: MessageTimestamps
  private let limit = 512
  private let unavailable = ConversationRead(page: nil, pane: nil)

  init(anchor: ConversationAnchor, snapshot: FocusedComposerSnapshot, now: Date = Date()) {
    self.anchor = anchor
    self.inputFrame = snapshot.inputFrameAX
    self.windowFrame = snapshot.windowFrameAX
    self.contentFrame = snapshot.contentFrameAX
    self.browserURL = snapshot.browserURL
    self.dates = MessageTimestamps(now: now)
  }

  func read() throws -> ConversationRead {
    try Task.checkCancellation()
    guard anchor.path.count >= 3 else { return unavailable }
    let result: ConversationRead
    switch anchor.app {
    case .messages: result = messages()
    case .discord: result = discord()
    case .instagram: result = instagram()
    default: result = unavailable
    }
    try Task.checkCancellation()
    return result
  }

  private func messages() -> ConversationRead {
    let entry = Node(anchor.path[1])
    guard entry.identifier == "MessageEntryView", entry.frame.width > 0,
          entry.frame.contains(CGPoint(x: inputFrame.midX, y: inputFrame.midY)) else { return unavailable }
    let pane = CGRect(x: entry.frame.minX, y: windowFrame.minY + 75, width: entry.frame.width,
                      height: max(0, entry.frame.minY - windowFrame.minY - 75))
    let parent = Node(anchor.path[2])
    guard let list = parent.children.lazy.map(Node.init).first(where: { $0.identifier == "TranscriptCollectionView" }) else {
      return ConversationRead(page: nil, pane: pane)
    }
    var rows: [(MessageTimestamps.Bubble, Date?, Bool)] = []
    var day: Date?
    for element in list.children.suffix(limit) {
      if Task.isCancelled { return unavailable }
      let row = Node(element, reading: "AXDescription")
      guard row.role == "AXGroup" else { continue }
      let description = row.extra
      if let bubble = MessageTimestamps.bubble(description) {
        rows.append((bubble, day, row.frame.intersects(pane)))
      } else if description.isEmpty, row.children.count == 1, let first = row.children.first {
        let caption = Node(first, reading: "AXDescription")
        if caption.role == "AXStaticText", let timestamp = dates.parse(caption.extra) {
          day = timestamp
        }
      }
    }
    var upper = dates.now
    let messages = rows.reversed().map { bubble, day, visible -> ChatMessage in
      let date = dates.parse(bubble.clock, on: day, before: upper)
      if let date { upper = date }
      return ChatMessage(bubble.text, author: bubble.author, sentAt: date, visible: visible)
    }
    return ConversationRead(page: rows.isEmpty ? nil : ConversationPage(
      messages: messages.reversed(), reachedReadLimit: list.children.count > limit), pane: pane,
      watch: .init(element: list.element))
  }

  // Discord exposes a local profile label in a separate status region. Never traverse
  // the server or channel navigation trees or use their names to identify a speaker.
  private func discordProfile() -> String? {
    guard let document = contentFrame else { return nil }
    for index in (1..<anchor.path.count).reversed() {
      let parent = Node(anchor.path[index])
      guard parent.role == "AXGroup", parent.frame.width >= document.width * 0.9,
            (2...12).contains(parent.children.count) else { continue }
      for branch in parent.children where !CFEqual(branch, anchor.path[index - 1]) {
        let column = Node(branch)
        guard column.role == "AXGroup", column.subrole != "AXLandmarkNavigation",
              column.frame.maxX <= inputFrame.minX + 10,
              column.frame.height >= document.height * 0.6, column.children.count <= 12 else { continue }
        for item in column.children {
          let region = Node(item)
          guard region.subrole == "AXLandmarkRegion", region.frame.height <= 110,
                abs(region.frame.maxY - column.frame.maxY) < 40,
                region.string("AXDescription").localizedCaseInsensitiveContains("status"),
                let bar = region.children.last else { continue }
          let controls = Node(bar)
          guard (4...16).contains(controls.children.count) else { continue }
          let buttons = controls.children.map { Node($0, reading: "AXDescription") }
          guard buttons.contains(where: { $0.role == "AXButton" && $0.extra == "User Settings" }),
                buttons.contains(where: { Self.isDiscordMuteSwitch(role: $0.role, subrole: $0.subrole, label: $0.extra) }),
                let profile = buttons.first, profile.role == "AXGroup", profile.children.count == 3,
                Node(profile.children[0]).string("AXDescription").localizedCaseInsensitiveContains("status") else { continue }
          let label = Node(profile.children[1])
          guard label.children.count == 1 else { continue }
          let name = Node(label.children[0])
          guard name.role == "AXStaticText" else { continue }
          let value = name.string("AXValue")
          if !value.isEmpty, value.count <= 80 { return value }
        }
      }
    }
    return nil
  }

  static func isDiscordMuteSwitch(role: String, subrole: String, label: String) -> Bool {
    // Electron can expose a switch as the subrole of an AXCheckBox.
    (role == "AXSwitch" || (role == "AXCheckBox" && subrole == "AXSwitch")) &&
      (label == "Mute" || label == "Unmute")
  }

  static func discordAuthor(_ name: String, profile: String?, settings: ConversationPreferences) -> ChatMessage.Author {
    guard !name.isEmpty else { return .unknown }
    if name == profile || settings.discordDisplayNames.contains(name) { return .me }
    guard profile?.isEmpty == false || !settings.discordDisplayNames.isEmpty else { return .unknown }
    return .participant(name)
  }

  // A media-only post has no message-content node. Inspect only the matching
  // accessories subtree. Reactions, reply previews and file names are not posts.
  static func mediaLabel(role: String, description: String, width: CGFloat) -> String? {
    guard width >= 48 else { return nil }
    if role == "AXButton" {
      switch description.lowercased() {
      case "gif": return "[Shared a GIF]"
      case "image", "open image": return "[Shared an image]"
      case "video", "play video": return "[Shared a video]"
      default: return nil
      }
    }
    return role == "AXImage" ? "[Shared an image]" : nil
  }

  private func discordMedia(in accessories: Node) -> String? {
    var stack = [(accessories, 0)]
    for _ in 0..<24 {
      guard !Task.isCancelled, let (node, depth) = stack.popLast() else { break }
      if let label = Self.mediaLabel(role: node.role, description: node.extra, width: node.frame.width) {
        return label
      }
      guard node.role == "AXGroup", depth < 6 else { continue }
      for child in node.children.prefix(6).reversed() {
        stack.append((Node(child, reading: "AXDescription"), depth + 1))
      }
    }
    return nil
  }

  /// Look only at siblings above the composer, in the same column, below the nearest
  /// document boundary. Never descend into browser controls, a thread list or a nested document.
  private func transcriptPane(discord: Bool) -> Node? {
    let box = inputFrame
    let center = box.midX
    for index in 1..<min(18, anchor.path.count) {
      if Task.isCancelled { break }
      let parent = Node(anchor.path[index])
      guard parent.role != "AXWebArea", parent.role != "AXWindow", parent.subrole != "AXLandmarkNavigation" else { break }
      guard parent.children.count > 1, parent.frame.height > box.height + 50 else { continue }
      for element in parent.children.prefix(12) where !CFEqual(element, anchor.path[index - 1]) {
        let sibling = Node(element)
        let bounds = sibling.frame
        guard sibling.isContainer, sibling.subrole != "AXLandmarkNavigation",
              bounds.minX <= center, bounds.maxX >= center, bounds.height >= 50, bounds.width >= box.width * 0.75,
              bounds.minY < box.minY, bounds.maxY <= box.minY + 22,
              abs(bounds.maxY - box.minY) < 120 else { continue }
        if discord {
          if let list = discordList(sibling, depth: 5) { return list }
        } else {
          var candidate = sibling
          for _ in 0..<5 {
            guard candidate.children.count == 1, let child = candidate.children.first else { break }
            let node = Node(child)
            guard node.isContainer, node.subrole != "AXApplicationGroup" else { break }
            candidate = node
          }
          if candidate.children.suffix(16).contains(where: { Node($0).subrole == "AXApplicationGroup" }) {
            return candidate
          }
        }
      }
      if parent.subrole == "AXLandmarkMain" { break }
    }
    return nil
  }

  private func discordList(_ node: Node, depth: Int) -> Node? {
    guard depth > 0, !Task.isCancelled, node.isContainer, node.frame.height >= 40,
          node.frame.minX <= inputFrame.midX, node.frame.maxX >= inputFrame.midX,
          node.subrole != "AXLandmarkNavigation" else { return nil }
    if node.role == "AXList" { return node }
    for child in node.children.prefix(8) {
      if let list = discordList(Node(child), depth: depth - 1) { return list }
    }
    return nil
  }

  // Chromium joins nested text nodes without consistently inserting a space.
  // For coverage only, ignore whitespace. The comparison digest uses the original UTF-8.
  static func coversMessages(_ text: String, messages: [ChatMessage]) -> Bool {
    guard !messages.isEmpty else { return false }
    let content = text.filter { !$0.isWhitespace }
    var start = content.startIndex
    for message in messages {
      let value = message.text.filter { !$0.isWhitespace }
      guard !Task.isCancelled, !value.isEmpty,
            let match = content.range(of: value, options: .literal, range: start..<content.endIndex)
      else { return false }
      start = match.upperBound
    }
    return true
  }

  private func webPage(_ rows: [ChatMessage], list: Node) -> ConversationPage {
    let capped = list.children.count > limit
    guard !capped, rows.count >= 12, anchor.settings.window > 0,
          rows.allSatisfy({ $0.sentAt != nil }),
          let revision = TranscriptRevision(list, messages: rows) else {
      return ConversationPage(messages: rows, reachedReadLimit: capped)
    }
    return ConversationPage(messages: rows) { [self, revision] in
      guard !Task.isCancelled, CGPreflightScreenCaptureAccess(),
            let current = transcriptPane(discord: anchor.app == .discord) else { return false }
      return revision.matches(current)
    }
  }

  private func discord() -> ConversationRead {
    guard let raw = browserURL, let origin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: raw),
          origin.host == "discord.com" || origin.host.hasSuffix(".discord.com"),
          origin.segments.count >= 3, origin.segments[0] == "channels",
          let list = transcriptPane(discord: true) else { return unavailable }
    let channel = origin.segments[2]
    let profile = discordProfile()
    var rows: [ChatMessage] = []
    var author = ChatMessage.Author.unknown
    var matched = false
    var previous: (node: Node, id: String, sentAt: Date, visible: Bool)?
    var candidates: [(node: Node, id: String, sentAt: Date, visible: Bool)] = []
    let cutoff = dates.now.addingTimeInterval(-anchor.settings.window)
    for element in list.children.suffix(limit) {
      if Task.isCancelled { return unavailable }
      let row = Node(element)
      guard let info = MessageTimestamps.discordID(row.identifier, inChannel: channel) else { continue }
      matched = true
      let visible = row.frame.height > 1 && row.frame.intersects(list.frame)
      if anchor.settings.window == 0 && !visible { continue }
      if anchor.settings.window > 0 && info.sentAt < cutoff {
        previous = (row, info.id, info.sentAt, visible)
        continue
      }
      // Keep a preceding label for split sensitive values. The history filter
      // removes this out-of-window row after cross-message redaction.
      if let previous, candidates.isEmpty { candidates.append(previous) }
      candidates.append((row, info.id, info.sentAt, visible))
    }
    for info in candidates {
      if Task.isCancelled { return unavailable }
      let row = info.node
      guard let article = row.children.lazy.map(Node.init).first(where: { $0.subrole == "AXDocumentArticle" }) else {
        author = .unknown
        continue
      }
      var value = ""
      var accessories: Node?
      for child in article.children.prefix(15) {
        let node = Node(child)
        if node.identifier == "message-content-" + info.id {
          value = node.text()
        } else if node.identifier == "message-accessories-" + info.id {
          accessories = node
        } else if node.role == "AXHeading" {
          author = .unknown
          if let user = node.children.lazy.map(Node.init).first(where: { $0.identifier == "message-username-" + info.id }),
             let button = user.children.first {
            let name = AccessibilityTracker.attr(button, "AXTitle") as? String ?? ""
            author = Self.discordAuthor(name, profile: profile, settings: anchor.settings)
          }
        }
      }
      if value.isEmpty, author.isIncoming, let accessories {
        value = discordMedia(in: accessories) ?? ""
      }
      guard !value.isEmpty else { continue }
      rows.append(ChatMessage(value, author: author, sentAt: info.sentAt, id: info.id, visible: info.visible))
    }
    // A pending route transition must never fall back to a screenshot of the previous channel.
    if !matched && list.children.suffix(12).contains(where: { Node($0).identifier.hasPrefix("chat-messages-") }) {
      return ConversationRead(page: .init(messages: []), pane: nil)
    }
    return ConversationRead(page: matched ? webPage(rows, list: list) : nil,
                            pane: list.frame, watch: .init(element: list.element))
  }

  private func instagram() -> ConversationRead {
    guard let list = transcriptPane(discord: false) else { return unavailable }
    var rows: [ChatMessage] = []
    var groupTime: Date?
    for element in list.children.suffix(limit) {
      if Task.isCancelled { return unavailable }
      let row = Node(element)
      if row.role == "AXStaticText", abs(row.frame.midX - list.frame.midX) < 50 {
        groupTime = dates.parse(row.string("AXValue"))
        continue
      }
      guard row.subrole == "AXApplicationGroup", row.frame.width > list.frame.width * 0.5 else { continue }
      guard let article = row.children.lazy.map(Node.init).first(where: { $0.subrole == "AXDocumentArticle" }) else { continue }
      let visible = article.frame.height > 1 && article.frame.intersects(list.frame)
      let title = article.string("AXTitle")
      let value = title.isEmpty ? article.text() : title
      guard !value.isEmpty else { continue }
      let author = Self.directAuthor(article: article.frame, list: list.frame)
      rows.append(ChatMessage(value, author: author, sentAt: groupTime, visible: visible))
    }
    return ConversationRead(page: rows.isEmpty ? nil : webPage(rows, list: list),
                            pane: list.frame, watch: .init(element: list.element))
  }

  static func directAuthor(article: CGRect, list: CGRect) -> ChatMessage.Author {
    guard article.width > 0, article.width < list.width, list.width > 0,
          abs(article.midX - list.midX) > 2 else { return .unknown }
    return article.midX > list.midX ? .me : .other
  }
}
