import CoreGraphics
import Foundation

// MARK: - Supported Chat Applications & Masking Profiles

public enum SupportedChatApp: String, Codable, CaseIterable, Sendable {
    case messages = "messages"
    case discord = "discord"
    case instagram = "instagram"
    case genericBrowserChat = "browser_chat"
    case generic = "generic"

    public var displayName: String {
        switch self {
        case .messages: return "Messages (iMessage)"
        case .discord: return "Discord"
        case .instagram: return "Instagram"
        case .genericBrowserChat: return "Browser Chat"
        case .generic: return "Generic Chat"
        }
    }
}

public enum MaskingStrategy: String, Codable, Sendable {
    /// Samples uniform interior RGB color from empty textbox region (Discord, Instagram).
    case flatSolidColor
    /// Clones a clean vertical glass column strip from immediately right of the placeholder (macOS Liquid Glass Messages).
    case verticalGradientClone
}

/// Geometry and styling profile describing inner text region and placeholder area within an app's composer box.
public struct ComposerVisualProfile: Equatable, Codable, Sendable {
    public let app: SupportedChatApp
    public let strategy: MaskingStrategy
    /// Leading horizontal inset inside the AX text element frame before placeholder text starts (points).
    public let leadingTextInset: CGFloat
    /// Trailing horizontal inset reserved for right-side buttons like emoji/GIF/mic icons (points).
    public let trailingIconInset: CGFloat
    /// Top & bottom vertical insets inside the AX text element frame (points).
    public let verticalInset: CGFloat
    /// Approximate width of the native placeholder string to mask when using vertical gradient cloning (points).
    public let placeholderMaskWidth: CGFloat
    /// Horizontal offset after the caret so the native blinking caret remains uncovered (points).
    public let caretClearance: CGFloat
    /// Soft horizontal feather width (points) for gradient clone blending.
    public let featherWidth: CGFloat
    /// Font size used for ghost text rendering (points).
    public let fontSize: CGFloat
    /// Ghost text opacity over the sampled background (0.0...1.0).
    public let ghostTextAlpha: CGFloat

    public init(
        app: SupportedChatApp,
        strategy: MaskingStrategy,
        leadingTextInset: CGFloat,
        trailingIconInset: CGFloat,
        verticalInset: CGFloat,
        placeholderMaskWidth: CGFloat,
        caretClearance: CGFloat,
        featherWidth: CGFloat,
        fontSize: CGFloat,
        ghostTextAlpha: CGFloat
    ) {
        self.app = app
        self.strategy = strategy
        self.leadingTextInset = leadingTextInset
        self.trailingIconInset = trailingIconInset
        self.verticalInset = verticalInset
        self.placeholderMaskWidth = placeholderMaskWidth
        self.caretClearance = caretClearance
        self.featherWidth = featherWidth
        self.fontSize = fontSize
        self.ghostTextAlpha = ghostTextAlpha
    }

    public static func defaultProfile(for app: SupportedChatApp) -> ComposerVisualProfile {
        switch app {
        case .discord:
            return ComposerVisualProfile(
                app: .discord,
                strategy: .flatSolidColor,
                leadingTextInset: 6,
                trailingIconInset: 120,
                verticalInset: 5,
                placeholderMaskWidth: 260,
                caretClearance: 2,
                featherWidth: 4,
                fontSize: 16,
                ghostTextAlpha: 0.39
            )
        case .messages:
            return ComposerVisualProfile(
                app: .messages,
                strategy: .verticalGradientClone,
                leadingTextInset: 10,
                trailingIconInset: 36,
                verticalInset: 4,
                placeholderMaskWidth: 96,
                caretClearance: 2,
                featherWidth: 10,
                fontSize: 13.5,
                ghostTextAlpha: 0.48
            )
        case .instagram:
            return ComposerVisualProfile(
                app: .instagram,
                strategy: .flatSolidColor,
                leadingTextInset: 6,
                trailingIconInset: 96,
                verticalInset: 5,
                placeholderMaskWidth: 160,
                caretClearance: 2,
                featherWidth: 4,
                fontSize: 14,
                ghostTextAlpha: 0.48
            )
        case .genericBrowserChat, .generic:
            return ComposerVisualProfile(
                app: app,
                strategy: .flatSolidColor,
                leadingTextInset: 6,
                trailingIconInset: 48,
                verticalInset: 5,
                placeholderMaskWidth: 180,
                caretClearance: 2,
                featherWidth: 4,
                fontSize: 14,
                ghostTextAlpha: 0.46
            )
        }
    }
}

// MARK: - Window, Focus & Geometry Snapshots

/// Screen geometry descriptor in AppKit bottom-left coordinates (for display mapping & tests).
public struct DisplayDescriptor: Equatable, Sendable {
    public let id: UInt32
    /// Display frame in AppKit global coordinates (origin bottom-left of primary screen).
    public let appKitFrame: CGRect
    /// Backing pixel scale factor (e.g. 2.0 on Retina).
    public let scaleFactor: CGFloat
    public let isPrimary: Bool

    public init(id: UInt32, appKitFrame: CGRect, scaleFactor: CGFloat, isPrimary: Bool) {
        self.id = id
        self.appKitFrame = appKitFrame
        self.scaleFactor = scaleFactor
        self.isPrimary = isPrimary
    }
}

/// Focused composer metadata captured via Accessibility (AX coordinates: origin top-left of primary screen).
public struct FocusedComposerSnapshot: Equatable, Sendable {
    public let focusToken: UUID
    public let bundleIdentifier: String
    public let appName: String
    public let windowTitle: String
    public let browserURL: String?
    public let windowID: UInt32?
    /// Focused window frame in AX top-left global coordinates.
    public let windowFrameAX: CGRect
    /// Focused text input frame in AX top-left global coordinates.
    public let inputFrameAX: CGRect
    /// Verified conversation / web-document container frame in AX top-left coordinates (excludes browser tab bar / address bar).
    public let contentFrameAX: CGRect?
    /// Caret bounding rect in AX top-left global coordinates if available.
    public private(set) var caretFrameAX: CGRect?
    /// Accessibility role (e.g., AXTextArea, AXTextField, AXSecureTextField).
    public let axRole: String
    public let axSubrole: String?
    public let axDescription: String?
    /// True if the field is a password or secure input field.
    public let isSecureField: Bool
    /// True if browser/window metadata indicates Private/Incognito browsing.
    public let isPrivateWindow: Bool
    /// True if the field currently has positive evidence of zero user-entered text.
    public let isEmpty: Bool
    /// A selected thread may expose a visible composer before it owns keyboard focus.
    public private(set) var hasKeyboardFocus: Bool
    // Swift considers canonically equivalent strings equal. An editor can change
    // their UTF-16 lengths without moving the caret onscreen. Match the exact
    // draft used by insertion even when all other snapshot fields are unchanged.
    private struct EditorText: Equatable, Sendable {
        let value: String
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.value.utf8.elementsEqual(rhs.value.utf8)
        }
    }
    private let editorText: EditorText?
    /// Only populated with consent, a collapsed selection and a verified end-of-draft caret.
    public var draft: String? { editorText?.value }

    func hasSameDraft(as other: Self?) -> Bool {
        editorText == other?.editorText
    }

    public var canSuggestInline: Bool {
        isEmpty || (hasKeyboardFocus && draft?.isEmpty == false && caretFrameAX != nil)
    }
    /// Detected placeholder text exposed by AX, if any.
    public let placeholderValue: String?
    /// Window process identifier.
    public let processID: Int32

    /// Messages resizes an edited composer when its Send button appears. Only post-write
    /// readback may allow that reflow. The focused element, conversation and viewport stay bound.
    public func matchesFocusTarget(_ other: Self, allowInputReflow: Bool = false) -> Bool {
        focusToken == other.focusToken && hasKeyboardFocus == other.hasKeyboardFocus && bundleIdentifier == other.bundleIdentifier &&
        processID == other.processID && windowID == other.windowID &&
        windowTitle == other.windowTitle && browserURL == other.browserURL &&
        windowFrameAX == other.windowFrameAX && contentFrameAX == other.contentFrameAX &&
        (allowInputReflow || (inputFrameAX == other.inputFrameAX && hasSameDraft(as: other)))
    }

    /// Caret geometry is a drawing hint. A blinking caret must not invalidate a verified action.
    public func matchesComposer(_ other: Self?) -> Bool {
        guard var other else { return false }
        if draft == nil { other.caretFrameAX = caretFrameAX }
        return self == other
    }

    /// Only an end caret that moved within the exact same verified draft can
    /// reposition an existing reply. Never treat a lost caret as a move.
    func movedDraftCaret(from previous: Self?) -> Bool {
        guard var previous, !isEmpty, hasKeyboardFocus, draft?.isEmpty == false,
              !isSecureField, !isPrivateWindow,
              let caretFrameAX, let before = previous.caretFrameAX,
              before != caretFrameAX, caretFrameAX.height > 0,
              inputFrameAX.insetBy(dx: -1, dy: -2).contains(CGPoint(x: caretFrameAX.maxX, y: caretFrameAX.midY))
        else { return false }
        previous.caretFrameAX = caretFrameAX
        return self == previous
    }

    /// Only gaining focus in the same empty, already previewed editor can
    /// keep the preview on screen. Losing focus is never equivalent.
    func focusesPreview(_ other: Self?) -> Bool {
        guard var other, !other.hasKeyboardFocus, hasKeyboardFocus,
              isEmpty, draft == nil, !isSecureField, !isPrivateWindow else { return false }
        other.hasKeyboardFocus = true
        return matchesComposer(other)
    }

    public init(
        focusToken: UUID = UUID(),
        bundleIdentifier: String,
        appName: String,
        windowTitle: String,
        browserURL: String? = nil,
        windowID: UInt32? = nil,
        windowFrameAX: CGRect,
        inputFrameAX: CGRect,
        contentFrameAX: CGRect? = nil,
        caretFrameAX: CGRect? = nil,
        axRole: String,
        axSubrole: String? = nil,
        axDescription: String? = nil,
        isSecureField: Bool,
        isPrivateWindow: Bool = false,
        isEmpty: Bool,
        hasKeyboardFocus: Bool = true,
        draft: String? = nil,
        placeholderValue: String? = nil,
        processID: Int32 = 0
    ) {
        self.focusToken = focusToken
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.windowID = windowID
        self.windowFrameAX = windowFrameAX
        self.inputFrameAX = inputFrameAX
        self.contentFrameAX = contentFrameAX
        self.caretFrameAX = caretFrameAX
        self.axRole = axRole
        self.axSubrole = axSubrole
        self.axDescription = axDescription
        self.isSecureField = isSecureField
        self.isPrivateWindow = isPrivateWindow
        self.isEmpty = isEmpty
        self.hasKeyboardFocus = hasKeyboardFocus
        self.editorText = isEmpty ? nil : draft.map(EditorText.init)
        self.placeholderValue = placeholderValue
        self.processID = processID
    }
}

/// Immutable token binding an accepted suggestion to the exact displayed text, generation, and focused composer.
public struct DisplayedSuggestionToken: Equatable, Sendable {
    public let generationID: UInt64
    public let suggestionID: UUID
    public let text: String
    public let focusToken: UUID

    public init(generationID: UInt64, suggestionID: UUID, text: String, focusToken: UUID) {
        self.generationID = generationID
        self.suggestionID = suggestionID
        self.text = text
        self.focusToken = focusToken
    }
}

// MARK: - Suggestions & Details Payloads

public struct ReplySuggestion: Equatable, Codable, Sendable, Identifiable {
    /// Bound the text carried by one editor input event, excluding any existing draft.
    public static let maximumInsertionUTF16Count = 1024

    public let id: UUID
    public let text: String
    public let tone: String

    public init(id: UUID = UUID(), text: String, tone: String) {
        self.id = id
        self.text = text
        self.tone = tone
    }

    enum CodingKeys: String, CodingKey {
        case text
        case tone
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.text = try container.decode(String.self, forKey: .text)
        self.tone = try container.decode(String.self, forKey: .tone)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(tone, forKey: .tone)
    }
}

public struct TermExplanation: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let term: String
    public let explanation: String

    public init(id: UUID = UUID(), term: String, explanation: String) {
        self.id = id
        self.term = term
        self.explanation = explanation
    }

    enum CodingKeys: String, CodingKey {
        case term
        case explanation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.term = try container.decode(String.self, forKey: .term)
        self.explanation = try container.decode(String.self, forKey: .explanation)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(term, forKey: .term)
        try container.encode(explanation, forKey: .explanation)
    }
}

public struct SuggestionBundle: Equatable, Codable, Sendable {
    public let suggestions: [ReplySuggestion]
    public let topicSummary: String
    public let terms: [TermExplanation]
    public let answerToUserQuestion: String?

    public init(
        suggestions: [ReplySuggestion],
        topicSummary: String = "",
        terms: [TermExplanation] = [],
        answerToUserQuestion: String? = nil
    ) {
        self.suggestions = suggestions
        self.topicSummary = topicSummary
        self.terms = terms
        self.answerToUserQuestion = answerToUserQuestion
    }
}

public enum SuggestionRequestMode: String, Codable, Sendable {
    /// Fast low-quota ambient inline ghost suggestion (text OCR only unless vision explicitly requested).
    case ambientGhost
    /// Rich "More Details" breakdown (topic explanation, slang/terms, 4-5 reply angles, optional window screenshot).
    case moreDetails
    /// User asked a follow-up question or gave a steering instruction inside the More Details panel.
    case steerOrAsk
}

public struct SuggestionRequest: Equatable, Sendable {
    // Scheduling hint for the on-device queue only. Never sent to a provider.
    var isLocalPreview = false
    public let generationID: UInt64
    public let app: SupportedChatApp
    public let windowTitle: String
    public let ocrTranscript: String
    public let contextCharacterLimit: Int
    public let draftPrefix: String?
    public let mode: SuggestionRequestMode
    public let userSteeringPrompt: String?
    public let personaStyle: ReplyPersonaStyle
    public let voice: PersonalVoice?
    public let hasSpeakerLabels: Bool
    /// Structural media metadata for the newest verified incoming turn.
    public let targetMedia: ChatMessage.Media?
    /// Optional PNG-encoded window screenshot (only attached for `moreDetails` / `steerOrAsk` when enabled).
    public let screenshotPNGData: Data?

    public init(
        generationID: UInt64,
        app: SupportedChatApp,
        windowTitle: String,
        ocrTranscript: String,
        contextCharacterLimit: Int = 4_000,
        draftPrefix: String? = nil,
        mode: SuggestionRequestMode,
        userSteeringPrompt: String? = nil,
        personaStyle: ReplyPersonaStyle = .casualLowercase,
        voice: PersonalVoice? = nil,
        hasSpeakerLabels: Bool = false,
        targetMedia: ChatMessage.Media? = nil,
        screenshotPNGData: Data? = nil
    ) {
        self.generationID = generationID
        self.app = app
        self.windowTitle = windowTitle
        self.ocrTranscript = ocrTranscript
        self.contextCharacterLimit = min(ConversationPreferences.maximumCharacters, max(1, contextCharacterLimit))
        self.draftPrefix = draftPrefix
        self.mode = mode
        self.userSteeringPrompt = userSteeringPrompt
        self.personaStyle = personaStyle
        self.voice = voice
        self.hasSpeakerLabels = hasSpeakerLabels
        self.targetMedia = hasSpeakerLabels ? targetMedia : nil
        self.screenshotPNGData = screenshotPNGData
    }
}

public enum ReplyPersonaStyle: String, Codable, CaseIterable, Sendable {
    case casualLowercase = "casual_lowercase"
    case naturalFriendly = "natural_friendly"
    case conciseDirect = "concise_direct"
    case custom = "custom"

    public var displayName: String {
        switch self {
        case .casualLowercase: return "Casual, lowercase"
        case .naturalFriendly: return "Friendly"
        case .conciseDirect: return "Concise"
        case .custom: return "Custom"
        }
    }

    public var styleInstructions: String {
        switch self {
        case .casualLowercase:
            return "Sound like a real person texting casually: short, natural, mostly lowercase, light punctuation, no robotic phrasing or corporate politeness."
        case .naturalFriendly:
            return "Sound warm, conversational, and natural like a close friend or peer. Keep messages concise and authentic."
        case .conciseDirect:
            return "Keep replies very short, clear, and to the point (3 to 10 words max)."
        case .custom:
            return "Match the user's custom style preference concisely and naturally."
        }
    }
}

// MARK: - Configuration & Runtime State

public struct AutospeakConfig: Equatable, Codable, Sendable {
    public var isEnabled: Bool
    public var enabledApps: Set<SupportedChatApp>
    public var enabledBrowserBundleIDs: Set<String>
    /// Strict HTTPS host allowlist for `.genericBrowserChat` tabs (e.g., `web.whatsapp.com`).
    public var allowedBrowserChatHosts: Set<String>
    public var excludedBundleIDs: Set<String>
    public var excludedTitleKeywords: [String]
    public var personaStyle: ReplyPersonaStyle
    public var customStylePrompt: String
    public var debounceSeconds: TimeInterval
    public var minimumRequestIntervalSeconds: TimeInterval
    /// Opt in to a masked, OCR-redacted image of visible incoming messages in Details.
    public var attachScreenshotForDetails: Bool
    public var codexExecutablePath: String?
    public var codexModel: String?
    // Optional storage keeps existing installations on their chosen Codex model.
    private var selectedCLI: ReplyProvider?
    private var providerModels: [String: String]?
    private var providerExecutables: [String: String]?
    private var interimReplies: Bool?

    public var provider: ReplyProvider {
        get { selectedCLI ?? .codex }
        set { selectedCLI = newValue == .codex ? nil : newValue }
    }
    public var providerModel: String? {
        get { provider == .codex ? codexModel : providerModels?[provider.rawValue] }
        set {
            if provider == .codex { codexModel = newValue; return }
            var models = providerModels ?? [:]
            models[provider.rawValue] = newValue
            providerModels = models.isEmpty ? nil : models
        }
    }
    public var providerExecutable: String? {
        get { provider == .codex ? codexExecutablePath : providerExecutables?[provider.rawValue] }
        set {
            if provider == .codex { codexExecutablePath = newValue; return }
            var paths = providerExecutables ?? [:]
            paths[provider.rawValue] = newValue
            providerExecutables = paths.isEmpty ? nil : paths
        }
    }
    public var temporaryLocalReplies: Bool {
        get { interimReplies ?? false }
        set { interimReplies = newValue }
    }
    public var usesToolForInlineReplies: Bool {
        !refreshesOnDevice || (conversation.automaticSuggestions && !usesLocalModel)
    }
    public var canUseLocalWorker: Bool { isEnabled && (usesLocalModel || refreshesOnDevice || temporaryLocalReplies) }
    var canPrewarmLocalWorker: Bool {
        isEnabled && conversation.automaticSuggestions && (usesLocalModel || temporaryLocalReplies)
    }
    public var includesDetailsImage: Bool {
        provider == .codex && attachScreenshotForDetails && conversation.historyMinutes == 0
    }
    // Never silently carry a paid speed choice over to another model.
    private var inlineSpeeds: [String: CodexSpeed]?
    public var inlineSpeed: CodexSpeed {
        get { inlineSpeeds?[codexModel ?? ""] ?? .standard }
        set {
            var selected = inlineSpeeds ?? [:]
            selected[codexModel ?? ""] = newValue == .standard ? nil : newValue
            inlineSpeeds = selected.isEmpty ? nil : selected
        }
    }
    private var localInline: Bool?
    private var remoteRefresh: Bool?
    // Older versions ignored remoteRefresh when the tool handled inline
    // replies. Only an explicit choice enables local refresh in that case.
    private var localRefreshOnly: Bool?
    private var fullHistoryOnDevice: Bool?
    public var usesLocalModel: Bool {
        get { localInline ?? false }
        set { localInline = newValue }
    }
    public var refreshWithCodex: Bool {
        get { remoteRefresh ?? false }
        set {
            remoteRefresh = newValue
            if newValue { localRefreshOnly = nil }
        }
    }
    public var refreshesOnDevice: Bool {
        get { usesLocalModel ? !refreshWithCodex : localRefreshOnly == true }
        set {
            remoteRefresh = !newValue
            localRefreshOnly = !usesLocalModel && newValue ? true : nil
        }
    }

    /// Change only the automatic route, preserving the effective Option-R
    /// choice even for preferences saved before the two could be set apart.
    public mutating func setInlineRoute(onDevice: Bool) {
        guard onDevice != usesLocalModel else { return }
        let refresh = refreshesOnDevice
        usesLocalModel = onDevice
        refreshesOnDevice = refresh
    }
    public var fullLocalHistory: Bool {
        get { fullHistoryOnDevice ?? false }
        set { fullHistoryOnDevice = newValue }
    }
    public var codexTimeoutSeconds: TimeInterval
    /// Inline preview budget in grapheme clusters. Longer replies open in Details.
    public var maxGhostTextCharacters: Int

    /// Changing a positive preview width only affects rendering and Tab's
    /// expansion behavior. A change to or from zero also affects generation.
    public func changesOnlyPreviewLength(from previous: Self) -> Bool {
        guard maxGhostTextCharacters > 0, previous.maxGhostTextCharacters > 0,
              maxGhostTextCharacters != previous.maxGhostTextCharacters else { return false }
        var updated = previous
        updated.maxGhostTextCharacters = maxGhostTextCharacters
        return updated == self
    }
    // An absent key in pre-history preferences preserves all existing app and privacy settings.
    private var conversationPreferences: ConversationPreferences?
    public var conversation: ConversationPreferences {
        get { conversationPreferences ?? .init() }
        set { conversationPreferences = newValue }
    }

    public init(
        isEnabled: Bool = true,
        enabledApps: Set<SupportedChatApp> = [.messages, .discord, .instagram],
        enabledBrowserBundleIDs: Set<String> = [
            "com.apple.Safari",
            "com.google.Chrome",
            "company.thebrowser.Browser",
            "com.brave.Browser",
            "com.microsoft.edgemac",
            "org.mozilla.firefox"
        ],
        allowedBrowserChatHosts: Set<String> = [
            "web.whatsapp.com",
            "www.messenger.com",
            "messenger.com",
            "app.slack.com"
        ],
        excludedBundleIDs: Set<String> = [
            "com.1password.1password",
            "com.agilebits.onepassword7",
            "com.bitwarden.desktop",
            "com.apple.keychainaccess",
            "com.apple.Passwords",
            "com.apple.systempreferences",
            "com.apple.SystemSettings"
        ],
        excludedTitleKeywords: [String] = [
            "private browsing",
            "incognito",
            "inprivate",
            "password",
            "sign in",
            "log in",
            "two-factor",
            "2fa",
            "bank",
            "wallet",
            "recovery phrase",
            "seed phrase"
        ],
        personaStyle: ReplyPersonaStyle = .casualLowercase,
        customStylePrompt: String = "",
        debounceSeconds: TimeInterval = 0.4,
        minimumRequestIntervalSeconds: TimeInterval = 2.0,
        attachScreenshotForDetails: Bool = false,
        codexExecutablePath: String? = nil,
        codexModel: String? = nil,
        codexTimeoutSeconds: TimeInterval = 25.0,
        maxGhostTextCharacters: Int = 140,
        conversation: ConversationPreferences? = nil
    ) {
        self.isEnabled = isEnabled
        self.enabledApps = enabledApps
        self.enabledBrowserBundleIDs = enabledBrowserBundleIDs
        self.allowedBrowserChatHosts = allowedBrowserChatHosts
        self.excludedBundleIDs = excludedBundleIDs
        self.excludedTitleKeywords = excludedTitleKeywords
        self.personaStyle = personaStyle
        self.customStylePrompt = customStylePrompt
        self.debounceSeconds = debounceSeconds
        self.minimumRequestIntervalSeconds = minimumRequestIntervalSeconds
        self.attachScreenshotForDetails = attachScreenshotForDetails
        self.codexExecutablePath = codexExecutablePath
        self.codexModel = codexModel
        self.codexTimeoutSeconds = codexTimeoutSeconds
        self.maxGhostTextCharacters = maxGhostTextCharacters
        self.conversationPreferences = conversation
    }
}

public enum AutospeakStatus: Equatable, Sendable {
    case paused
    case permissionsRequired(accessibility: Bool, screenRecording: Bool)
    case idle
    case watching(SupportedChatApp)
    case generating(SupportedChatApp)
    case showingGhost(app: SupportedChatApp, suggestionIndex: Int, total: Int)
    case error(String)
}

// MARK: - Masking Output Descriptor

public struct RGBA8Color: Equatable, Sendable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8
    public let a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: CGFloat(a) / 255.0
        )
    }

    /// Relative luminance in [0, 1] for selecting legible dimmed ghost text color.
    public var relativeLuminance: Double {
        let rf = Double(r) / 255.0
        let gf = Double(g) / 255.0
        let bf = Double(b) / 255.0
        return 0.2126 * rf + 0.7152 * gf + 0.0722 * bf
    }
}

public struct GhostOverlayRenderPlan: Equatable, Sendable {
    public let app: SupportedChatApp
    public let showsTabHint: Bool
    /// Overlay window frame in AppKit global coordinates (points).
    public let overlayFrameAppKit: CGRect
    /// Local text drawing rect inside the overlay (points, origin bottom-left).
    public let textRectLocal: CGRect
    /// Local rect over which the original placeholder is masked (points, origin bottom-left).
    public let maskRectLocal: CGRect
    /// Backing scale factor for Retina rendering.
    public let scaleFactor: CGFloat
    /// Effective masking strategy chosen for this composer.
    public let strategy: MaskingStrategy
    /// Sampled flat background fill color (always populated as fallback / flat color).
    public let sampledBackgroundColor: RGBA8Color
    /// Recommended ghost text foreground color with contrast-aware opacity.
    public let ghostTextColor: RGBA8Color
    /// Font size in points.
    public let fontSize: CGFloat
    /// Feather width in points for gradient clone edges.
    public let featherWidth: CGFloat
    /// Inferred baseline of a native placeholder, in local bottom-left points.
    public let baseline: CGFloat?

    public init(
        overlayFrameAppKit: CGRect,
        textRectLocal: CGRect,
        maskRectLocal: CGRect,
        scaleFactor: CGFloat,
        strategy: MaskingStrategy,
        sampledBackgroundColor: RGBA8Color,
        ghostTextColor: RGBA8Color,
        fontSize: CGFloat,
        featherWidth: CGFloat,
        baseline: CGFloat? = nil,
        app: SupportedChatApp = .generic,
        showsTabHint: Bool = false
    ) {
        self.app = app
        self.showsTabHint = showsTabHint
        self.overlayFrameAppKit = overlayFrameAppKit
        self.textRectLocal = textRectLocal
        self.maskRectLocal = maskRectLocal
        self.scaleFactor = scaleFactor
        self.strategy = strategy
        self.sampledBackgroundColor = sampledBackgroundColor
        self.ghostTextColor = ghostTextColor
        self.fontSize = fontSize
        self.featherWidth = featherWidth
        self.baseline = baseline
    }
}

// MARK: - Protocols for Dependency Injection & Simulated Testing

public protocol SuggestionBackend: Sendable {
    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle
}

public struct CapturedWindowContext: Sendable {
    public let transcript: String
    public let page: ConversationPage?
    public let screenshotPNGData: Data?
    /// The capture provider isolated identified incoming bodies before encoding.
    public let screenshotIsIncomingOnly: Bool
    public let composerBackgroundPatch: CGImage?
    public let composerCropOriginInWindowPixels: CGPoint

    public init(
        transcript: String,
        page: ConversationPage? = nil,
        screenshotPNGData: Data? = nil,
        screenshotIsIncomingOnly: Bool = false,
        composerBackgroundPatch: CGImage? = nil,
        composerCropOriginInWindowPixels: CGPoint = .zero
    ) {
        self.transcript = transcript
        self.page = page
        self.screenshotPNGData = screenshotPNGData
        self.screenshotIsIncomingOnly = screenshotIsIncomingOnly
        self.composerBackgroundPatch = composerBackgroundPatch
        self.composerCropOriginInWindowPixels = composerCropOriginInWindowPixels
    }
}

public protocol WindowContextCapturing: Sendable {
    func captureContext(
        for snapshot: FocusedComposerSnapshot,
        includePNGData: Bool
    ) async throws -> CapturedWindowContext
    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext
}

public extension WindowContextCapturing {
    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        try await captureContext(for: snapshot, includePNGData: false)
    }
}

public enum InsertionResult: Sendable, Equatable {
    case verified
    /// The same editor changed after an approved write, but its formatted
    /// value could not be confirmed verbatim.
    case editorChanged
    case failed
}

public protocol TextInserting: Sendable {
    /// Inserts text into the focused composer. Implementations MUST NEVER synthesize Enter/Return.
    @MainActor
    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool

    @MainActor
    func insertAndCheck(_ text: String, into snapshot: FocusedComposerSnapshot) async -> InsertionResult
}

public extension TextInserting {
    @MainActor
    func insertAndCheck(_ text: String, into snapshot: FocusedComposerSnapshot) async -> InsertionResult {
        await insertText(text, into: snapshot) ? .verified : .failed
    }
}

public enum AutospeakError: Error, Equatable, LocalizedError, Sendable {
    case codexNotFound(String)
    case codexNotAuthenticated(String)
    case codexFailed(exitCode: Int32, stderr: String)
    case codexTimedOut
    case invalidModelResponse(String)
    case privacyBlocked(String)
    case captureUnavailable(String)
    case invalidGeometry(String)

    public var errorDescription: String? {
        switch self {
        case .codexNotFound(let detail): return "Codex CLI not found: \(detail)"
        case .codexNotAuthenticated(let detail): return "Codex CLI not logged in: \(detail)"
        case .codexFailed(let code, let stderr): return "Codex exited (\(code)): \(stderr)"
        case .codexTimedOut: return "Codex suggestion request timed out."
        case .invalidModelResponse(let detail): return "Invalid model output: \(detail)"
        case .privacyBlocked(let reason): return "Blocked by privacy guard: \(reason)"
        case .captureUnavailable(let reason): return "Window capture unavailable: \(reason)"
        case .invalidGeometry(let reason): return "Invalid textbox geometry: \(reason)"
        }
    }
}
