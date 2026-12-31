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
  struct Body: Equatable {
    let frame: CGRect
    let attachmentID: String?
  }
  private var incoming: [Body] = []
  private var excluded: [CGRect] = []

  mutating func record(row: CGRect, body: CGRect?, author: ChatMessage.Author, attachmentID: String? = nil) {
    guard author.isIncoming, let body else { excluded.append(row); return }
    let bounds = row.intersection(body)
    if !bounds.isEmpty { incoming.append(Body(frame: bounds, attachmentID: attachmentID)) }
  }

  var allowed: [Body] {
    incoming.filter { body in !excluded.contains { !$0.intersection(body.frame).isEmpty } }
  }
}

/// Only a list located inside the verified conversation pane can be observed.
struct TranscriptWatch: @unchecked Sendable {
  let element: AXUIElement
}

/// The fields used to bind an article, its sender and its body to one Discord row.
protocol ConversationElement {
  associatedtype Handle
  init(_ element: Handle, reading attribute: String?)
  var element: Handle { get }
  var role: String { get }
  var subrole: String { get }
  var identifier: String { get }
  var frame: CGRect { get }
  var children: [Handle] { get }
  var extra: String { get }
  func string(_ key: String) -> String
}

private struct Node: ConversationElement {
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
    let attributes = AccessibilityRead.attributes(element, keys) ?? []
    func at(_ index: Int) -> Any? { attributes.indices.contains(index) ? attributes[index] : nil }
    role = at(0) as? String ?? ""
    subrole = at(1) as? String ?? ""
    let domID = at(2) as? String ?? ""
    identifier = domID.isEmpty ? at(3) as? String ?? "" : domID
    var rect = CGRect.zero
    if let value = at(4) as CFTypeRef?, CFGetTypeID(value) == AXValueGetTypeID() {
      _ = AXValueGetValue(value as! AXValue, .cgRect, &rect)
    }
    frame = rect
    children = at(5) as? [AXUIElement] ?? []
    extra = at(6) as? String ?? ""
  }

  func string(_ key: String) -> String {
    Self.string(element, key)
  }

  static func string(_ element: AXUIElement, _ key: String) -> String {
    AccessibilityTracker.attr(element, key) as? String ?? ""
  }
}

private extension ConversationElement {
  var isContainer: Bool { ["AXGroup", "AXList", "AXScrollArea", "AXTable", "AXRow"].contains(role) }

  var isQuotedContainer: Bool {
    role == "AXBlockQuote" || subrole == "AXBlockQuote" || role == "AXArticle" ||
      subrole == "AXArticle" || subrole == "AXDocumentArticle"
  }

  var isDiscordPreview: Bool {
    isQuotedContainer || role == "AXHeading" ||
      identifier.hasPrefix("message-reply-") || identifier.hasPrefix("message-username-") ||
      identifier.hasPrefix("message-content-") || identifier.hasPrefix("message-accessories-")
  }

  func discordText(depth: Int = 5, remaining: inout Int) -> String? {
    guard depth > 0, !Task.isCancelled else { return nil }
    switch role {
    case "AXStaticText": return string("AXValue")
    case "AXImage": return string("AXDescription")
    case "AXLink", "AXGroup":
      guard children.count <= 32, children.count <= remaining else { return nil }
      remaining -= children.count
      var words: [String] = []
      for child in children {
        let part = Self(child, reading: nil)
        // A nested preview also makes the enclosing rectangle unsafe for OCR.
        guard !part.isDiscordPreview,
              let value = part.discordText(depth: depth - 1, remaining: &remaining) else { return nil }
        if !value.isEmpty { words.append(value) }
      }
      return words.joined(separator: " ")
    default: return ""
    }
  }
}

/// Only a verified continuation can reuse the previous sender's heading.
struct DiscordPost<Element: ConversationElement> {
  let row: Element.Handle
  let identifier: String
  let id: String
  let label: ConversationReader.DiscordLabel
  var heading: String? {
    if case .sender(let name) = label { return name }
    return nil
  }
  let text: String
  let media: ChatMessage.Media?
  let bodyFrame: CGRect?
  let checkMetadata: Bool

  /// Sender label only, for a row above the page. Its body and attachments are never requested.
  static func label(of node: Element, id: String) -> ConversationReader.DiscordLabel? {
    ConversationReader.discordParts(of: node, id: id)?.label
  }

  init?(_ node: Element, id: String) {
    guard let parts = ConversationReader.discordParts(of: node, id: id) else { return nil }
    row = node.element
    identifier = node.identifier
    self.id = id
    label = parts.label
    checkMetadata = parts.checkMetadata
    let body = parts.readBody()
    text = body.text
    media = body.media
    bodyFrame = body.frame
  }
}

enum DiscordServer {
  static func id(_ value: String) -> String? {
    guard (16...20).contains(value.utf8.count), value.first != "0",
          value.utf8.allSatisfy({ (48...57).contains($0) }), UInt64(value) != nil else { return nil }
    return value
  }

  static func fromInput(_ input: String) -> String? {
    guard input.utf8.count <= 2048 else { return nil }
    let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if let server = id(value) { return server }
    guard let route = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: value),
          ["discord.com", "www.discord.com", "canary.discord.com", "ptb.discord.com"].contains(route.host),
          (3...4).contains(route.segments.count), route.segments[0] == "channels",
          route.segments.dropFirst(2).allSatisfy({ id($0) != nil }) else { return nil }
    return id(route.segments[1])
  }
}

struct DiscordSource<Element: ConversationElement> {
  let profile: (element: Element.Handle, name: String)?
  /// The row above the page whose label names the sender of the first rows.
  var leader: (row: Element.Handle, identifier: String, id: String, name: String)?
  private(set) var messages: [ChatMessage] = []
  private var posts: [DiscordPost<Element>]? = []
  private var direct = IndexSet()

  init(profile: (element: Element.Handle, name: String)?) {
    self.profile = profile
  }

  mutating func append(_ parsed: DiscordPost<Element>?, id: String, index: Int, sentAt: Date, visible: Bool,
                       group: inout ConversationReader.DiscordGroup) -> ChatMessage {
    let post = parsed?.id == id ? parsed : nil
    let sender = group.read(post.map { ($0.label, !$0.text.isEmpty) }, index: index, sentAt: sentAt)
    let message = ChatMessage(post?.text ?? "", author: sender.keep ? sender.author : .unknown,
                              sentAt: sentAt, id: id, visible: visible, media: post?.media)
    // A failed parse still replaces this ID in history. No direct check can
    // bind that row, so discard the whole verification table for this page.
    if let post {
      if post.media != nil || post.text.isEmpty || post.checkMetadata { direct.insert(messages.count) }
      posts?.append(post)
    } else {
      posts = nil
    }
    messages.append(message)
    return message
  }

  func directPosts(in text: String) -> [DiscordPost<Element>]? {
    guard let posts, posts.count == messages.count,
          let gaps = ConversationReader.markerGaps(text, messages: messages, media: direct) else { return nil }
    return gaps.map { posts[$0] }
  }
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

  init?(_ source: DiscordSource<Node>, text: String) {
    guard let profile = source.profile, let direct = source.directPosts(in: text) else { return nil }
    account = profile.element
    name = Self.digest(profile.name)
    leader = source.leader.map { ($0.row, $0.identifier, $0.id, Self.digest($0.name)) }
    posts = direct.map { original in
      return Post(row: original.row, identifier: original.identifier, id: original.id,
                  heading: original.heading.map(Self.digest), text: Self.digest(original.text), media: original.media)
    }
  }

  func matches(profile: (element: AXUIElement, name: String)?) -> Bool {
    // A stale AX label can still answer AXValue after a document switch.
    guard let profile, CFEqual(account, profile.element), Self.digest(profile.name) == name else { return false }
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
  let discord: DiscordRevision

  private static func content(_ list: AXUIElement) -> String? {
    var range: CFTypeRef?
    var value: CFTypeRef?
    guard !Task.isCancelled, !AccessibilityRead.interrupted,
          AXUIElementCopyParameterizedAttributeValue(list, "AXTextMarkerRangeForUIElement" as CFString,
                                                      list, &range) == .success,
          let range, CFGetTypeID(range) == AXTextMarkerRangeGetTypeID(),
          AXUIElementCopyParameterizedAttributeValue(list, "AXStringForTextMarkerRange" as CFString,
                                                      range, &value) == .success,
          let string = value as? String, !string.isEmpty, string.utf8.count <= 2_097_152 else { return nil }
    return string
  }

  init?(_ list: Node, source: DiscordSource<Node>) {
    guard let text = Self.content(list.element), let revision = DiscordRevision(source, text: text) else { return nil }
    discord = revision
    element = list.element
    children = list.children
    digest = SHA256.hash(data: Data(text.utf8))
  }

  func matches(_ list: Node, profile: () -> (element: AXUIElement, name: String)?) -> Bool {
    guard CFEqual(element, list.element), children.count == list.children.count,
          zip(children, list.children).allSatisfy({ CFEqual($0, $1) }),
          let text = Self.content(list.element) else { return false }
    return SHA256.hash(data: Data(text.utf8)) == digest && discord.matches(profile: profile())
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

  func read(hasScreenAccess: () -> Bool = CGPreflightScreenCaptureAccess) throws -> ConversationRead {
    try Task.checkCancellation()
    // Check on every read. An anchor lookup or a failed screenshot can
    // suspend the caller before the initial traversal or a fallback.
    try ScreenCaptureService.requireScreenAccess(hasScreenAccess)
    guard anchor.path.count >= 3 else { return unavailable }
    let result = try AccessibilityRead.complete {
      switch anchor.app {
      case .messages: messages()
      case .discord: discord()
      case .instagram: instagram()
      default: unavailable
      }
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
    guard let list = Self.messagesList(in: parent, excluding: entry, same: { CFEqual($0, $1) }) else {
      return ConversationRead(page: nil, pane: pane)
    }
    let result = Self.messages(in: list, dates: dates, pane: pane, limit: limit, collectRegions: collectRegions)
    if Task.isCancelled { return unavailable }
    return ConversationRead(page: result.page, pane: pane, watch: .init(element: list.element),
                            regions: result.regions)
  }

  static func messages<Element: ConversationElement>(in list: Element, dates: MessageTimestamps,
                                                    pane: CGRect, limit: Int, collectRegions: Bool = false)
    -> (page: ConversationPage?, regions: MessageRegions) {
    var rows: [MessageTimestamps.Row] = []
    var regions = MessageRegions()
    guard limit > 0 else { return (nil, regions) }
    // A separator is identified by an empty row description. Looking behind the
    // limit would also read old message bodies, so leave a truncated day unknown.
    var day: MessageTimestamps.Day = list.children.count > limit ? .invalid : .unspecified
    for element in list.children.suffix(limit) {
      if Task.isCancelled { return (nil, regions) }
      let row = Element(element, reading: "AXDescription")
      guard row.role == "AXGroup" else { continue }
      let description = row.extra
      let bubble = dates.bubble(description)
      let visible = row.frame.intersects(pane)
      if collectRegions, visible {
        regions.record(row: row.frame, body: row.frame, author: bubble?.author ?? .unknown)
      }
      if let bubble {
        rows.append((bubble, day, visible))
      } else if description.isEmpty, row.children.count == 1, let first = row.children.first {
        let caption = Element(first, reading: "AXDescription")
        if caption.role == "AXStaticText" {
          day = dates.messageDay(after: caption.extra, inheriting: day)
        }
      }
    }
    return (rows.isEmpty ? nil : ConversationPage(
      messages: dates.messages(from: rows), reachedReadLimit: list.children.count > limit), regions)
  }

  static func messagesList<Element: ConversationElement>(in parent: Element, excluding entry: Element,
                                                        same: (Element.Handle, Element.Handle) -> Bool) -> Element? {
    for child in parent.children where !same(child, entry.element) {
      let node = Element(child, reading: nil)
      if node.identifier == "TranscriptCollectionView" { return node }
    }
    return nil
  }

  // Discord exposes a local profile label in a separate status region. Never traverse
  // the server or channel navigation trees or use their names to identify a speaker.
  private func discordProfile() -> (element: AXUIElement, name: String)? {
    guard let document = contentFrame else { return nil }
    var account: (element: AXUIElement, name: String)?
    for index in 1..<anchor.path.count {
      // The account column can be replaced during transcript discovery.
      guard !Task.isCancelled else { return nil }
      let parent = Node(anchor.path[index])
      // The browser may have other Discord documents in sibling panes.
      if parent.role == "AXWebArea" { return account }
      guard !parent.role.isEmpty, parent.role != "AXWindow" else { return nil }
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
                Node.string(profile.children[0], "AXDescription").localizedCaseInsensitiveContains("status") else { continue }
          let label = Node(profile.children[1])
          guard label.children.count == 1 else { continue }
          let name = Node(label.children[0])
          guard name.role == "AXStaticText" else { continue }
          let value = name.string("AXValue")
          guard account == nil, Self.validDiscordName(value) else { return nil }
          account = (name.element, value)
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

  private static func validDiscordName(_ name: String) -> Bool {
    !name.isEmpty && name.count <= 80 && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func discordAuthor(_ name: String, profile: String?, settings: ConversationPreferences,
                            serverNames: [String] = []) -> ChatMessage.Author {
    guard validDiscordName(name) else { return .unknown }
    if name == profile || settings.discordDisplayNames.contains(name) || serverNames.contains(name) { return .me }
    // A configured nickname proves a match, but cannot rule out the account's
    // normal display name when the profile in this document is unavailable.
    guard let profile, validDiscordName(profile) else { return .unknown }
    return .participant(name)
  }

  /// The sender label of one row. An empty name could not be read.
  enum DiscordLabel: Equatable { case continuation, sender(String) }

  /// A second article can be a quoted post. Its position alone cannot identify the reply.
  static func messageArticle<Element>(_ children: some Sequence<Element>, subrole: (Element) -> String) -> Element? {
    var article: Element?
    for (index, child) in children.enumerated() {
      guard index < 32 else { return nil }
      if subrole(child) == "AXDocumentArticle" {
        guard article == nil else { return nil }
        article = child
      }
    }
    return article
  }

  struct DiscordParts<Element: ConversationElement> {
    let label: DiscordLabel
    let content: Element?
    let accessories: Element?
    let checkMetadata: Bool

    func readBody() -> (text: String, media: ChatMessage.Media?, frame: CGRect?) {
      // Limit the entire subtree, including wide runs of nested formatting.
      var remaining = 256
      if let content, let text = content.discordText(remaining: &remaining),
         !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return (text, nil, content.frame)
      }
      if let accessories, let media = discordMedia(in: accessories) {
        return (media.kind.label, media.kind, media.frame)
      }
      return ("", nil, nil)
    }
  }

  /// Read metadata first. The reply preview may have its own article, username
  /// and attachment. Never read their values or select them by position.
  static func discordParts<Element: ConversationElement>(of row: Element, id: String) -> DiscordParts<Element>? {
    guard !id.isEmpty, !row.role.isEmpty, row.children.count <= 32 else { return nil }
    var match: DiscordParts<Element>?
    var articleCount = 0
    // Limit extra metadata reads across all anonymous groups in this row.
    var wrapperBudget = 12
    var headingBudget = 48
    for child in row.children {
      let article = Element(child, reading: nil)
      guard article.subrole == "AXDocumentArticle" else { continue }
      articleCount += 1
      guard !article.role.isEmpty, !article.children.isEmpty, article.children.count <= 15 else { return nil }
      var content: Element?
      var accessories: Element?
      var username: Element?
      var canInherit = true
      var checkMetadata = false
      func readHeading(_ heading: Element) -> Bool {
        canInherit = false
        guard heading.children.count <= 32, heading.children.count <= headingBudget else { return false }
        headingBudget -= heading.children.count
        for handle in heading.children {
          let user = Element(handle, reading: nil)
          guard user.identifier == "message-username-" + id else { continue }
          guard username == nil, user.role != "AXList", !user.isQuotedContainer else { return false }
          username = user
        }
        return true
      }

      for handle in article.children {
        let part = Element(handle, reading: nil)
        guard !part.role.isEmpty else { return nil }
        if part.identifier == "message-content-" + id {
          guard content == nil, part.role != "AXHeading", !part.isQuotedContainer else { return nil }
          content = part
        } else if part.identifier == "message-accessories-" + id {
          guard accessories == nil, part.role != "AXHeading", !part.isQuotedContainer else { return nil }
          accessories = part
        } else if part.role == "AXHeading", !part.isQuotedContainer, !part.identifier.hasPrefix("message-reply-") {
          guard readHeading(part) else { return nil }
        } else if part.role == "AXGroup", part.identifier.isEmpty, part.subrole.isEmpty {
          // Discord can group the reply context and sender heading together.
          // Only inspect siblings here. Bodies and attachments stay article-scoped.
          wrapperBudget -= part.children.count
          guard wrapperBudget >= 0 else { return nil }
          var heading: Element?
          var ambiguous = false
          for handle in part.children {
            let metadata = Element(handle, reading: nil)
            guard !metadata.role.isEmpty else { return nil }
            if metadata.identifier == "message-reply-context-" + id {
              canInherit = false
              checkMetadata = true
            } else if metadata.role == "AXHeading", metadata.subrole.isEmpty, metadata.identifier.isEmpty {
              guard heading == nil else { return nil }
              heading = metadata
            } else if metadata.isDiscordPreview || (metadata.isContainer && !metadata.children.isEmpty) {
              canInherit = false
              checkMetadata = true
              ambiguous = true
            }
          }
          if let heading {
            wrapperBudget -= heading.children.count
            guard !ambiguous, wrapperBudget >= 0, readHeading(heading) else { return nil }
            checkMetadata = true
          }
        } else if part.isDiscordPreview || part.role == "AXList" || (part.isContainer && !part.children.isEmpty) {
          canInherit = false
          checkMetadata = true
        }
      }
      guard content != nil || accessories != nil || username != nil else { continue }
      guard match == nil else { return nil }
      let label: DiscordLabel
      if let username {
        label = .sender(discordName(username) ?? "")
      } else {
        label = canInherit ? .continuation : .sender("")
      }
      match = DiscordParts(label: label, content: content, accessories: accessories, checkMetadata: checkMetadata)
    }
    // Two articles with no bound sender cannot prove a grouped continuation.
    if articleCount > 1, match?.label == .continuation { return nil }
    return match
  }

  private static func discordName<Element: ConversationElement>(_ username: Element) -> String? {
    guard !username.role.isEmpty, username.children.count <= 8 else { return nil }
    var button: Element?
    for child in username.children {
      let item = Element(child, reading: nil)
      guard !item.role.isEmpty else { return nil }
      guard item.role == "AXButton" else { continue }
      guard button == nil else { return nil }
      button = item
    }
    guard let name = button?.string("AXTitle"), validDiscordName(name) else { return nil }
    return name
  }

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
    private let serverNames: [String]
    var author: ChatMessage.Author = .unknown
    private var previous: (index: Int, date: Date)?

    init(profile: String?, settings: ConversationPreferences, server: String? = nil) {
      self.profile = profile
      self.settings = settings
      serverNames = server.flatMap(DiscordServer.id).flatMap { settings.discordServerNames[$0] } ?? []
    }

    var canInherit: Bool {
      profile != nil || !settings.discordDisplayNames.isEmpty || !serverNames.isEmpty
    }

    mutating func start(with name: String) {
      author = discordAuthor(name, profile: profile, settings: settings, serverNames: serverNames)
    }

    mutating func read(_ row: (label: DiscordLabel, hasText: Bool)?, index: Int, sentAt: Date)
        -> (author: ChatMessage.Author, keep: Bool) {
      defer { previous = (index, sentAt) }
      guard let row else {
        author = .unknown
        return (.unknown, false)
      }
      if case .sender(let name) = row.label {
        start(with: name)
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

  private static func discordMedia<Element: ConversationElement>(in accessories: Element)
      -> (kind: ChatMessage.Media, frame: CGRect)? {
    var stack = [(accessories, 0)]
    for _ in 0..<24 {
      guard !Task.isCancelled, let (node, depth) = stack.popLast() else { break }
      let description = node.role == "AXButton" ? node.string("AXDescription") : ""
      if let kind = Self.mediaType(role: node.role, description: description, width: node.frame.width) {
        return (kind, node.frame)
      }
      guard node.role == "AXGroup", depth < 6 else { continue }
      for child in node.children.prefix(6).reversed() {
        let part = Element(child, reading: nil)
        if !part.isDiscordPreview { stack.append((part, depth + 1)) }
      }
    }
    return nil
  }

  /// A probe finds the list, never its message content. Chromium can
  /// recycle a row while older messages are being read, so fetch its
  /// children and geometry at the time the row is actually consumed.
  static func instagramList<Element: ConversationElement>(_ sibling: Element,
                                                          subrole: (Element.Handle) -> String) -> Element? {
    var list = sibling
    for _ in 0..<5 {
      guard list.children.count == 1, let child = list.children.first else { break }
      guard !Task.isCancelled else { return nil }
      let node = Element(child, reading: nil)
      if node.subrole == "AXApplicationGroup" { return list }
      guard node.isContainer else { return nil }
      list = node
    }
    for child in list.children.suffix(16) {
      guard !Task.isCancelled else { return nil }
      if subrole(child) == "AXApplicationGroup" { return list }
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
        } else if let list = Self.instagramList(sibling, subrole: { Node.string($0, "AXSubrole") }) {
          return list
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

  private func discordPage(_ source: DiscordSource<Node>, list: Node) -> ConversationPage {
    let rows = source.messages
    let capped = list.children.count > limit
    guard !capped, rows.count >= 12, anchor.settings.window > 0,
          rows.allSatisfy({ $0.sentAt != nil }),
          let revision = TranscriptRevision(list, source: source) else {
      return ConversationPage(messages: rows, reachedReadLimit: capped)
    }
    return ConversationPage(messages: rows) { [self, revision] in
      (try? AccessibilityRead.complete {
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess(),
              let current = transcriptPane(discord: true) else { return false }
        return revision.matches(current, profile: discordProfile) && CGPreflightScreenCaptureAccess()
      }) ?? false
    }
  }

  enum DiscordScan { case unmatched, matched, changed }

  /// Consume each matching row before fetching the next one. Keeping a page
  /// of child handles delays sender checks and lets recycled rows go stale.
  /// A nil cutoff limits the scan to visible posts.
  static func readDiscordRows<Element: ConversationElement>(
    in list: Element, channel: String, limit: Int, cutoff: Date?,
    consume: (_ index: Int, _ node: Element, _ id: String, _ sentAt: Date, _ visible: Bool) -> Void
  ) -> DiscordScan {
    var result = DiscordScan.unmatched
    var started = false
    var previous: (index: Int, identifier: String, id: String, sentAt: Date)?
    func visible(_ row: Element) -> Bool { row.frame.height > 1 && row.frame.intersects(list.frame) }
    for index in list.children.indices.suffix(limit) {
      guard !Task.isCancelled else { return .changed }
      var row = Element(list.children[index], reading: nil)
      guard let info = MessageTimestamps.discordID(row.identifier, inChannel: channel) else { continue }
      result = .matched
      if let cutoff {
        if info.sentAt < cutoff {
          if !started { previous = (index, row.identifier, info.id, info.sentAt) }
          continue
        }
      } else if !visible(row) { continue }
      // The preceding row may label a split secret. History redacts the
      // pair before removing this out-of-window row.
      if let prior = previous {
        guard !Task.isCancelled else { return .changed }
        let label = Element(list.children[prior.index], reading: nil)
        guard label.identifier == prior.identifier, !Task.isCancelled else { return .changed }
        consume(prior.index, label, prior.id, prior.sentAt, visible(label))
        previous = nil
        // Reading the label can trigger more AX visits. If either side
        // was recycled, discard the page rather than separate the pair.
        guard !Task.isCancelled else { return .changed }
        let identifier = row.identifier
        row = Element(list.children[index], reading: nil)
        guard row.identifier == identifier else { return .changed }
      }
      guard !Task.isCancelled else { return .changed }
      consume(index, row, info.id, info.sentAt, visible(row))
      started = true
    }
    return result
  }

  private func discord() -> ConversationRead {
    guard let raw = browserURL, let origin = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: raw),
          origin.host == "discord.com" || origin.host.hasSuffix(".discord.com"),
          origin.segments.count >= 3, origin.segments[0] == "channels",
          let list = transcriptPane(discord: true) else { return unavailable }
    let channel = origin.segments[2]
    var source = DiscordSource<Node>(profile: discordProfile())
    var regions = MessageRegions()
    let cutoff = anchor.settings.window > 0 ? dates.now.addingTimeInterval(-anchor.settings.window) : nil
    let children = list.children
    var group = DiscordGroup(profile: source.profile?.name, settings: anchor.settings, server: origin.segments[1])
    let scan = Self.readDiscordRows(in: list, channel: channel, limit: limit, cutoff: cutoff) {
      index, node, id, sentAt, visible in
      let post = DiscordPost(node, id: id)
      // Only the first row can inherit a label from outside the selected page.
      if source.messages.isEmpty, post?.label == .continuation, group.canInherit {
        let above = children[..<index].reversed().lazy.map { element -> DiscordHeader? in
          guard !Task.isCancelled else { return nil }
          let row = Node(element)
          guard let prior = MessageTimestamps.discordID(row.identifier, inChannel: channel),
                let label = DiscordPost.label(of: row, id: prior.id) else { return nil }
          return DiscordHeader(id: prior.id, sentAt: prior.sentAt, label: label)
        }
        if let leader = Self.discordGroupLeader(above: above, first: sentAt) {
          group.start(with: leader.name)
          source.leader = (children[index - 1 - leader.offset], "chat-messages-" + channel + "-" + leader.id,
                           leader.id, leader.name)
        }
      }
      let message = source.append(post, id: id, index: index, sentAt: sentAt,
                                  visible: visible, group: &group)
      if collectRegions, visible {
        // Only the attachment element of the matching Discord post supplies
        // an image region. A caption or a typed media label cannot do so.
        regions.record(row: node.frame, body: post?.bodyFrame, author: message.author,
                       attachmentID: post?.media != nil ? post?.id : nil)
      }
    }
    guard !Task.isCancelled, scan != .changed else { return unavailable }
    // A pending route transition must never fall back to a screenshot of the previous channel.
    if scan == .unmatched && list.children.suffix(12).contains(where: { Node($0).identifier.hasPrefix("chat-messages-") }) {
      return ConversationRead(page: .init(messages: []), pane: nil)
    }
    return ConversationRead(page: scan == .matched ? discordPage(source, list: list) : nil,
                            pane: list.frame, watch: .init(element: list.element), regions: regions)
  }

  struct InstagramBody {
    var text = ""
    var frame: CGRect?
    var uncaptionedImage: CGRect?
    var directionOnly: ChatMessage.Author?
  }

  /// An article's title can include the entire quoted message. Only use
  /// that title or its bounding box when every branch belongs to the body.
  static func instagramBody<Element: ConversationElement>(_ article: Element, in list: CGRect? = nil)
    -> InstagramBody {
    var leaves: [Element] = []
    var hasPreview = false
    var hasLink = false
    var remaining = 96
    var textBounds = CGRect.null
    var photoBounds = CGRect.null

    func appendChildren(of parent: Element, depth: Int, inLink: Bool = false) -> Bool {
      guard depth > 0, parent.children.count <= 32 else { return false }
      for child in parent.children {
        guard remaining > 0, !Task.isCancelled else { return false }
        remaining -= 1
        let node = Element(child, reading: nil)
        switch node.subrole {
        case "AXBlockQuote", "AXArticle", "AXDocumentArticle", "AXApplicationGroup", "AXHeading":
          hasPreview = true
          continue
        default: break
        }
        switch node.role {
        case "AXStaticText", "AXImage":
          guard node.children.isEmpty else { hasPreview = true; continue }
          leaves.append(node)
          if list != nil, !node.frame.isEmpty, article.frame.contains(node.frame) {
            if node.role == "AXStaticText" {
              // Text and inline links may be separate fragments of one line.
              textBounds = textBounds.union(node.frame)
            } else if !inLink, node.frame.width >= 48, node.frame.height >= 48 {
              photoBounds = photoBounds.union(node.frame)
            }
          }
        case "AXGroup", "AXLink":
          if node.role == "AXLink" { hasLink = true }
          guard appendChildren(of: node, depth: depth - 1, inLink: inLink || node.role == "AXLink") else { return false }
        default:
          hasPreview = true
        }
      }
      return true
    }

    guard appendChildren(of: article, depth: 5) else { return .init() }
    // A wide article can lean left even when its entire body is on the
    // sent side. Check the same leaves before reading a flattened title or
    // authorizing pixels. An avatar or a link preview cannot decide direction.
    if let list {
      let textSide = directAuthor(article: textBounds, list: list)
      let photoSide = directAuthor(article: photoBounds, list: list)
      if textSide == .me || photoSide == .me {
        let conflict = !textBounds.isNull && !photoBounds.isNull && textSide != photoSide
        return .init(directionOnly: conflict ? .unknown : .me)
      }
    }
    let title = hasPreview ? "" : article.string("AXTitle")
    if !title.isEmpty { return .init(text: title, frame: article.frame) }
    var words: [String] = []
    for node in leaves {
      guard !Task.isCancelled else { return .init() }
      let value = node.string(node.role == "AXStaticText" ? "AXValue" : "AXDescription")
      if !value.isEmpty { words.append(value) }
    }
    // An image without alt text can be the whole post. Avatars, link cards
    // and replies with a quoted preview cannot establish that on their own.
    if words.isEmpty, !hasPreview, !hasLink, leaves.count == 1,
       let image = leaves.first, image.role == "AXImage",
       image.frame.size.width >= 48, image.frame.size.height >= 48, article.frame.contains(image.frame) {
      return .init(uncaptionedImage: image.frame)
    }
    let text = words.joined(separator: " ")
    return .init(text: text, frame: !hasPreview && !text.isEmpty ? article.frame : nil)
  }

  private func instagram() -> ConversationRead {
    guard let list = transcriptPane(discord: false) else { return unavailable }
    guard let read = Self.instagram(in: list, dates: dates, limit: limit, collectRegions: collectRegions) else {
      return unavailable
    }
    return ConversationRead(page: read.page, pane: list.frame, watch: .init(element: list.element), regions: read.regions)
  }

  // Instagram identifies senders by position. A reused row can have the same
  // text and element handles but change sides, so re-read the article on Tab.
  static func instagram<Element: ConversationElement>(
    in list: Element, dates: MessageTimestamps, limit: Int, collectRegions: Bool
  ) -> (page: ConversationPage, regions: MessageRegions)? {
    var rows: [ChatMessage] = []
    var regions = MessageRegions()
    var groupTime: Date?
    for element in list.children.suffix(limit) {
      if Task.isCancelled { return nil }
      let row = Element(element, reading: nil)
      if row.role == "AXStaticText", abs(row.frame.midX - list.frame.midX) < 50 {
        groupTime = dates.parse(row.string("AXValue"))
        continue
      }
      guard row.subrole == "AXApplicationGroup", row.frame.width > list.frame.width * 0.5 else { continue }
      guard let article = Self.messageArticle(row.children.lazy.map { Element($0, reading: nil) }, subrole: { $0.subrole }) else {
        if collectRegions { regions.record(row: row.frame, body: nil, author: .unknown) }
        continue
      }
      let visible = article.frame.height > 1 && article.frame.intersects(list.frame)
      let side = Self.directAuthor(article: article.frame, list: list.frame)
      let checkBody = side != .me && article.frame.maxX > list.frame.midX && row.frame.contains(article.frame)
      let body = Self.instagramBody(article, in: checkBody ? list.frame : nil)
      let author = body.directionOnly ?? side
      if collectRegions, visible {
        regions.record(row: row.frame, body: body.frame, author: author)
      }
      // Direct exposes no verified attachment ID. Use the media label for
      // reply targeting without authorizing a crop of these pixels.
      if let image = body.uncaptionedImage, row.frame.contains(article.frame), image.intersects(list.frame) {
        let side = Self.directAuthor(article: image, list: list.frame)
        if author.isIncoming, side == author {
          rows.append(ChatMessage("", author: author, sentAt: groupTime, visible: visible, media: .image))
          continue
        }
        // A wide wrapper can straddle the center. Treat a right-aligned
        // image as sent for suppression only, never as a style sample.
        if side == .me {
          rows.append(ChatMessage("", author: .me, sentAt: groupTime, visible: visible))
          continue
        }
      }
      // Sent media sometimes has no accessible caption. Retain its direction
      // so the previous incoming post stays answered.
      guard !body.text.isEmpty || author == .me else { continue }
      rows.append(ChatMessage(body.text, author: author, sentAt: groupTime, visible: visible))
    }
    return (ConversationPage(messages: rows, reachedReadLimit: list.children.count > limit), regions)
  }

  static func directAuthor(article: CGRect, list: CGRect) -> ChatMessage.Author {
    guard !article.isNull, !article.isInfinite, !list.isNull, !list.isInfinite,
          article.minX.isFinite, article.maxX.isFinite, article.minY.isFinite, article.maxY.isFinite,
          list.minX.isFinite, list.maxX.isFinite, list.minY.isFinite, list.maxY.isFinite,
          article.size.width > 0, article.size.height > 0, article.width < list.width,
          list.size.width > 0, list.size.height > 0,
          article.minX >= list.minX, article.maxX <= list.maxX,
          abs(article.midX - list.midX) > max(12, list.width * 0.04) else { return .unknown }
    return article.midX > list.midX ? .me : .other
  }
}
