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
  var regions = MessageRegions()

  func matchesImageSource(_ other: ConversationRead) -> Bool {
    guard let page, !page.reachedReadLimit, other.page?.reachedReadLimit == false,
          let watch, let next = other.watch, CFEqual(watch.element, next.element) else { return false }
    return pane == other.pane && regions == other.regions && page.messages == other.page?.messages
  }
}

/// Captured only for opt-in visible history. A row can expose a quoted
/// message or a sender label outside the message body.
struct MessageRegions: Equatable {
  private var incoming: [CGRect] = []
  private var excluded: [CGRect] = []

  mutating func record(row: CGRect, body: CGRect?, author: ChatMessage.Author) {
    guard author.isIncoming, let body else { excluded.append(row); return }
    let bounds = row.intersection(body)
    if !bounds.isEmpty { incoming.append(bounds) }
  }

  var allowed: [CGRect] {
    incoming.filter { body in !excluded.contains { !$0.intersection(body).isEmpty } }
  }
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

  func text(depth: Int = 5, valueRequested: Bool = false) -> String {
    guard depth > 0, !Task.isCancelled else { return "" }
    switch role {
    case "AXStaticText": return valueRequested ? extra : string("AXValue")
    case "AXImage": return string("AXDescription")
    case "AXLink", "AXGroup", "AXHeading":
      return children.prefix(32).map { Node($0, reading: "AXValue").text(depth: depth - 1, valueRequested: true) }
        .filter { !$0.isEmpty }.joined(separator: " ")
    default: return ""
    }
  }
}

/// Discord has one article per post. A missing heading is a continuation,
/// while an unreadable heading must break the previous sender's group.
private struct DiscordPost {
  let row: AXUIElement
  let identifier: String
  let id: String
  let heading: String?
  let text: String
  let media: ChatMessage.Media?
  let bodyFrame: CGRect?

  private static func article(of node: Node) -> Node? {
    node.children.lazy.map(Node.init).first(where: { $0.subrole == "AXDocumentArticle" })
  }

  private static func sender(_ heading: Node, id: String) -> String {
    guard let user = heading.children.lazy.map(Node.init).first(where: { $0.identifier == "message-username-" + id }),
          let button = user.children.first else { return "" }
    return AccessibilityTracker.attr(button, "AXTitle") as? String ?? ""
  }

  /// Sender label only, for a row above the page. Its body and attachments are never requested.
  static func label(of node: Node, id: String) -> ConversationReader.DiscordLabel? {
    guard let article = article(of: node) else { return nil }
    var label = ConversationReader.DiscordLabel.continuation
    for child in article.children.prefix(15) {
      let part = Node(child)
      if part.role == "AXHeading" { label = .sender(sender(part, id: id)) }
    }
    return label
  }

  init?(_ node: Node, id: String) {
    guard let article = Self.article(of: node) else { return nil }
    row = node.element
    identifier = node.identifier
    self.id = id
    var sender: String?
    var value = ""
    var frame: CGRect?
    var accessories: Node?
    for child in article.children.prefix(15) {
      let part = Node(child)
      if part.identifier == "message-content-" + id {
        value = part.text()
        frame = part.frame
      } else if part.identifier == "message-accessories-" + id {
        accessories = part
      } else if part.role == "AXHeading" {
        sender = Self.sender(part, id: id)
      }
    }
    heading = sender
    if value.isEmpty, let accessories, let media = ConversationReader.discordMedia(in: accessories) {
      text = media.kind.label
      self.media = media.kind
      bodyFrame = media.frame
    } else {
      text = value
      media = nil
      bodyFrame = frame
    }
  }
}

private struct DiscordSource {
  var profile: (element: AXUIElement, name: String)?
  var posts: [DiscordPost] = []
  /// Rows which the text markers cannot confirm: attachments, and sent posts without readable text.
  var direct = IndexSet()
  /// The row above the page whose label names the sender of the first rows.
  var leader: (row: AXUIElement, identifier: String, id: String, name: String)?
}

/// Text markers sometimes omit a Discord attachment or a formatted message.
/// Bind each such row to its original element and re-read it on every check.
/// Retain hashes, never another copy of the post or the account name.
private struct DiscordRevision: @unchecked Sendable {
  private struct Post {
    let row: AXUIElement
    let identifier: String
    let id: String
    let heading: SHA256.Digest?
    let text: SHA256.Digest
    let media: ChatMessage.Media?
  }
  private let account: AXUIElement
  private let name: SHA256.Digest
  private let posts: [Post]
  // Its text was never read, so the markers cannot vouch for this row's label.
  private let leader: (row: AXUIElement, identifier: String, id: String, name: SHA256.Digest)?

  private static func digest(_ string: String) -> SHA256.Digest { SHA256.hash(data: Data(string.utf8)) }

  init?(_ source: DiscordSource, gaps: IndexSet) {
    guard let profile = source.profile else { return nil }
    account = profile.element
    name = Self.digest(profile.name)
    leader = source.leader.map { ($0.row, $0.identifier, $0.id, Self.digest($0.name)) }
    posts = gaps.map {
      let original = source.posts[$0]
      return Post(row: original.row, identifier: original.identifier, id: original.id,
                  heading: original.heading.map(Self.digest), text: Self.digest(original.text), media: original.media)
    }
  }

  func matches() -> Bool {
    guard let current = AccessibilityTracker.attr(account, "AXValue") as? String, Self.digest(current) == name else {
      return false
    }
    if let leader {
      let row = Node(leader.row)
      guard row.identifier == leader.identifier,
            case .sender(let fresh)? = DiscordPost.label(of: row, id: leader.id),
            Self.digest(fresh) == leader.name else { return false }
    }
    for saved in posts {
      guard !Task.isCancelled else { return false }
      let row = Node(saved.row)
      guard row.identifier == saved.identifier, let fresh = DiscordPost(row, id: saved.id),
            fresh.heading.map(Self.digest) == saved.heading, fresh.media == saved.media,
            Self.digest(fresh.text) == saved.text else { return false }
    }
    return true
  }
}

/// Compare the actual message list, including edits that preserve all row IDs.
/// Only the list's own range is requested. A document range could include other chats.
private struct TranscriptRevision: @unchecked Sendable {
  let element: AXUIElement
  let children: [AXUIElement]
  let digest: SHA256.Digest
  let discord: DiscordRevision?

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

  init?(_ list: Node, messages: [ChatMessage], source: DiscordSource?) {
    guard let text = Self.content(list.element),
          let gaps = ConversationReader.markerGaps(text, messages: messages, media: source?.direct ?? []) else { return nil }
    if let source {
      guard source.posts.count == messages.count, let revision = DiscordRevision(source, gaps: gaps) else { return nil }
      discord = revision
    } else {
      guard gaps.isEmpty else { return nil }
      discord = nil
    }
    element = list.element
    children = list.children
    digest = SHA256.hash(data: Data(text.utf8))
  }

  func matches(_ list: Node) -> Bool {
    guard CFEqual(element, list.element), children.count == list.children.count,
          zip(children, list.children).allSatisfy({ CFEqual($0, $1) }),
          let text = Self.content(list.element) else { return false }
    return SHA256.hash(data: Data(text.utf8)) == digest && (discord?.matches() ?? true)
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
  private let collectRegions: Bool
  private let limit = 512
  private let unavailable = ConversationRead(page: nil, pane: nil)

  init(anchor: ConversationAnchor, snapshot: FocusedComposerSnapshot, now: Date = Date(),
       collectRegions: Bool = false) {
    self.anchor = anchor
    self.inputFrame = snapshot.inputFrameAX
    self.windowFrame = snapshot.windowFrameAX
    self.contentFrame = snapshot.contentFrameAX
    self.browserURL = snapshot.browserURL
    self.dates = MessageTimestamps(now: now)
    self.collectRegions = collectRegions && anchor.settings.window == 0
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
    var regions = MessageRegions()
    var day: Date?
    for element in list.children.suffix(limit) {
      if Task.isCancelled { return unavailable }
      let row = Node(element, reading: "AXDescription")
      guard row.role == "AXGroup" else { continue }
      let description = row.extra
      let bubble = MessageTimestamps.bubble(description)
      let visible = row.frame.intersects(pane)
      if collectRegions, visible {
        regions.record(row: row.frame, body: row.frame, author: bubble?.author ?? .unknown)
      }
      if let bubble {
        rows.append((bubble, day, visible))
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
      watch: .init(element: list.element), regions: regions)
  }

  // Discord exposes a local profile label in a separate status region. Never traverse
  // the server or channel navigation trees or use their names to identify a speaker.
  private func discordProfile() -> (element: AXUIElement, name: String)? {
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
          if !value.isEmpty, value.count <= 80 { return (name.element, value) }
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

  /// The sender label of one row. An empty name could not be read.
  enum DiscordLabel: Equatable { case continuation, sender(String) }

  /// A row above the page, reduced to sender metadata.
  struct DiscordHeader: Equatable {
    let id: String
    let sentAt: Date
    let label: DiscordLabel
  }

  static let discordGroupLookback = 16
  /// Limit inherited names to adjacent posts close together in chronological order.
  static let discordGroupInterval: TimeInterval = 480

  /// The first row read can continue a group whose label is outside the window or scrolled
  /// out of view. `above` holds the rows directly before it, nearest first, and is consumed
  /// only up to the label. Anything except an unbroken run of this channel's posts ends
  /// the search without a sender: a divider, an unreadable row or label, or a longer pause.
  static func discordGroupLeader(above: some Sequence<DiscordHeader?>, first: Date) -> (offset: Int, id: String, name: String)? {
    var next = first
    for (offset, row) in above.prefix(discordGroupLookback).enumerated() {
      guard let row, (0...discordGroupInterval).contains(next.timeIntervalSince(row.sentAt)) else { return nil }
      if case .sender(let name) = row.label { return name.isEmpty ? nil : (offset, row.id, name) }
      next = row.sentAt
    }
    return nil
  }

  /// Stream the selected rows in order. A missing article, divider, omitted row
  /// or timestamp discontinuity means a continuation has no reliable author.
  struct DiscordGroup {
    let profile: String?
    let settings: ConversationPreferences
    var author: ChatMessage.Author = .unknown
    private var previous: (index: Int, date: Date)?

    init(profile: String?, settings: ConversationPreferences) {
      self.profile = profile
      self.settings = settings
    }

    mutating func read(_ row: (label: DiscordLabel, hasText: Bool)?, index: Int, sentAt: Date)
        -> (author: ChatMessage.Author, keep: Bool) {
      defer { previous = (index, sentAt) }
      guard let row else {
        author = .unknown
        return (.unknown, false)
      }
      if case .sender(let name) = row.label {
        author = discordAuthor(name, profile: profile, settings: settings)
      } else if let previous, index != previous.index + 1 ||
                  !(0...discordGroupInterval).contains(sentAt.timeIntervalSince(previous.date)) {
        author = .unknown
      }
      // A sticker, file or pending upload with no readable text still answers
      // the previous post when the sender is confirmed as the current user.
      return (author, row.hasText || author == .me)
    }
  }

  // For media-only posts use the matching accessories subtree. Reactions,
  // reply previews and file names do not establish a message body.
  static func mediaType(role: String, description: String, width: CGFloat) -> ChatMessage.Media? {
    guard width >= 48 else { return nil }
    if role == "AXButton" {
      switch description.lowercased() {
      case "gif": return .gif
      case "image", "open image": return .image
      case "video", "play video": return .video
      default: return nil
      }
    }
    return role == "AXImage" ? .image : nil
  }

  fileprivate static func discordMedia(in accessories: Node) -> (kind: ChatMessage.Media, frame: CGRect)? {
    var stack = [(accessories, 0)]
    for _ in 0..<24 {
      guard !Task.isCancelled, let (node, depth) = stack.popLast() else { break }
      if let kind = Self.mediaType(role: node.role, description: node.extra, width: node.frame.width) {
        return (kind, node.frame)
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
    markerGaps(text, messages: messages, media: [])?.isEmpty == true
  }

  static func markerGaps(_ text: String, messages: [ChatMessage], media: IndexSet) -> IndexSet? {
    guard !messages.isEmpty, (media.last ?? -1) < messages.count, media.count <= 8 else { return nil }
    let content = text.filter { !$0.isWhitespace }
    var gaps = media
    var start = content.startIndex
    for (index, message) in messages.enumerated() where !media.contains(index) {
      let value = message.text.filter { !$0.isWhitespace }
      guard !Task.isCancelled, !value.isEmpty else { return nil }
      if let match = content.range(of: value, options: .literal, range: start..<content.endIndex) {
        start = match.upperBound
      } else {
        // Out-of-order or missing repeated text cannot be attributed to one
        // specific row. Only a completely absent value can be checked separately.
        guard gaps.count < 8, content.range(of: value, options: .literal) == nil else { return nil }
        gaps.insert(index)
      }
    }
    return gaps.count < messages.count ? gaps : nil
  }

  private func webPage(_ rows: [ChatMessage], list: Node, source: DiscordSource? = nil) -> ConversationPage {
    let capped = list.children.count > limit
    guard !capped, rows.count >= 12, anchor.settings.window > 0,
          rows.allSatisfy({ $0.sentAt != nil }),
          let revision = TranscriptRevision(list, messages: rows, source: source) else {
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
    var source = DiscordSource(profile: discordProfile())
    var regions = MessageRegions()
    var rows: [ChatMessage] = []
    var matched = false
    typealias Candidate = (index: Int, node: Node, id: String, sentAt: Date, visible: Bool)
    var previous: Candidate?
    var candidates: [Candidate] = []
    let cutoff = dates.now.addingTimeInterval(-anchor.settings.window)
    let children = list.children
    for index in children.indices.suffix(limit) {
      if Task.isCancelled { return unavailable }
      let row = Node(children[index])
      guard let info = MessageTimestamps.discordID(row.identifier, inChannel: channel) else { continue }
      matched = true
      let visible = row.frame.height > 1 && row.frame.intersects(list.frame)
      if anchor.settings.window == 0 && !visible { continue }
      if anchor.settings.window > 0 && info.sentAt < cutoff {
        previous = (index, row, info.id, info.sentAt, visible)
        continue
      }
      // Keep a preceding label for split sensitive values. The history filter
      // removes this out-of-window row after cross-message redaction.
      if let previous, candidates.isEmpty { candidates.append(previous) }
      candidates.append((index, row, info.id, info.sentAt, visible))
    }
    let profile = source.profile?.name
    var group = DiscordGroup(profile: profile, settings: anchor.settings)
    for (offset, info) in candidates.enumerated() {
      if Task.isCancelled { return unavailable }
      guard let post = DiscordPost(info.node, id: info.id) else {
        _ = group.read(nil, index: info.index, sentAt: info.sentAt)
        if collectRegions { regions.record(row: info.node.frame, body: nil, author: .unknown) }
        continue
      }
      // Only the first row can inherit a label from outside the selected page.
      if offset == 0, post.heading == nil, profile != nil || !anchor.settings.discordDisplayNames.isEmpty {
        let above = children[..<info.index].reversed().lazy.map { element -> DiscordHeader? in
          guard !Task.isCancelled else { return nil }
          let row = Node(element)
          guard let prior = MessageTimestamps.discordID(row.identifier, inChannel: channel),
                let label = DiscordPost.label(of: row, id: prior.id) else { return nil }
          return DiscordHeader(id: prior.id, sentAt: prior.sentAt, label: label)
        }
        if let leader = Self.discordGroupLeader(above: above, first: info.sentAt) {
          group.author = Self.discordAuthor(leader.name, profile: profile, settings: anchor.settings)
          source.leader = (children[info.index - 1 - leader.offset], "chat-messages-" + channel + "-" + leader.id,
                           leader.id, leader.name)
        }
      }
      let sender = group.read((post.heading.map(DiscordLabel.sender) ?? .continuation, !post.text.isEmpty),
                              index: info.index, sentAt: info.sentAt)
      if collectRegions, info.visible {
        regions.record(row: info.node.frame, body: post.text.isEmpty ? nil : post.bodyFrame, author: sender.author)
      }
      guard sender.keep else { continue }
      if post.media != nil || post.text.isEmpty { source.direct.insert(rows.count) }
      source.posts.append(post)
      rows.append(ChatMessage(post.text, author: sender.author, sentAt: info.sentAt, id: info.id,
                              visible: info.visible, media: post.media))
    }
    // A pending route transition must never fall back to a screenshot of the previous channel.
    if !matched && list.children.suffix(12).contains(where: { Node($0).identifier.hasPrefix("chat-messages-") }) {
      return ConversationRead(page: .init(messages: []), pane: nil)
    }
    return ConversationRead(page: matched ? webPage(rows, list: list, source: source) : nil,
                            pane: list.frame, watch: .init(element: list.element), regions: regions)
  }

  private func instagram() -> ConversationRead {
    guard let list = transcriptPane(discord: false) else { return unavailable }
    var rows: [ChatMessage] = []
    var regions = MessageRegions()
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
      let author = Self.directAuthor(article: article.frame, list: list.frame)
      if collectRegions, visible {
        regions.record(row: row.frame, body: value.isEmpty ? nil : article.frame, author: author)
      }
      // Sent media sometimes has no accessible caption. Retain its direction
      // so the previous incoming post stays answered.
      guard !value.isEmpty || author == .me else { continue }
      rows.append(ChatMessage(value, author: author, sentAt: groupTime, visible: visible))
    }
    return ConversationRead(page: rows.isEmpty ? nil : webPage(rows, list: list),
                            pane: list.frame, watch: .init(element: list.element), regions: regions)
  }

  static func directAuthor(article: CGRect, list: CGRect) -> ChatMessage.Author {
    guard article.width > 0, article.width < list.width, list.width > 0,
          abs(article.midX - list.midX) > 2 else { return .unknown }
    return article.midX > list.midX ? .me : .other
  }
}
