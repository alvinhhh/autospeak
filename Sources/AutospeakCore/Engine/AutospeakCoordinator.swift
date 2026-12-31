import Combine
import CoreGraphics
import Foundation

@MainActor public final class AutospeakCoordinator: ObservableObject {
    @Published public var config: AutospeakConfig {
        didSet {
            if oldValue != config, !config.changesOnlyPreviewLength(from: oldValue) {
                preparationEnabled = Self.canPrepare(config)
                consecutiveFailures = 0
                retryBackendAt = .distantPast
                retryLocalAt = .distantPast
                clearMemory()
            }
        }
    }
    @Published public private(set) var status: AutospeakStatus = .idle
    @Published public private(set) var activeSnapshot: FocusedComposerSnapshot?
    @Published public private(set) var activeApp: SupportedChatApp?
    @Published public private(set) var currentBundle: SuggestionBundle?
    @Published public private(set) var selectedSuggestionIndex = 0
    @Published public private(set) var isGhostVisible = false
    @Published public private(set) var isDetailsOpen = false {
        didSet {
            if oldValue != isDetailsOpen { detailsRevision &+= 1 }
            if isDetailsOpen { localAlternatives = nil }
        }
    }
    @Published public private(set) var isCapturing = false
    @Published public private(set) var isGenerating = false
    @Published public private(set) var awaitingDebounce = false
    @Published public private(set) var contextSummary: ContextSummary?
    @Published public private(set) var requestCount = 0
    @Published public private(set) var localModelRequestCount = 0
    @Published public private(set) var localSuggestionCount = 0
    @Published public private(set) var preparedReplyCount = 0
    @Published public private(set) var personalMessageCount = 0
    private var nextDeadline: Date { max(detector.readyAt, automaticRetryDate, nextAllowedCaptureAt) }
    public var nextRequestDelay: TimeInterval { max(0, nextDeadline.timeIntervalSince(clock())) }
    public var nextRequestDate: Date {
        nextDeadline == .distantFuture ? .distantFuture : wallClock().addingTimeInterval(nextRequestDelay)
    }
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var latestComposerPatch: CGImage?
    @Published public private(set) var currentGenerationID: UInt64 = 0
    @Published public private(set) var bundleGenerationID: UInt64 = 0
    @Published public private(set) var memoryClearEpoch: UInt64 = 0
    /// Preserves the exact truncated reply the user pressed Tab on so Details displays it cleanly.
    @Published public private(set) var previewedTruncatedSuggestion: ReplySuggestion?
    /// Keep the displayed text available for an explicit copy when exact readback is unavailable.
    @Published public private(set) var pendingManualCopyReply: String?

    /// Optional live focus revalidator checked before capture, after capture, and before display/insertion.
    public var focusRevalidator: (@MainActor () -> FocusedComposerSnapshot?)?

    /// An unchanged page check should not invalidate the overlay or wake
    /// observers twice. Tab still waits for the authoritative check.
    private enum PageCheck: Equatable { case idle, polling, pendingReply(focused: Bool), tab }
    private var pageCheck = PageCheck.idle
    public var isCheckingPage: Bool { isCapturing || pageCheck != .idle }
    public var isBusy: Bool { isCheckingPage || isGenerating || isInserting }
    public var needsInlineCheck: Bool {
        config.conversation.automaticSuggestions || isGhostVisible || interruptedReply != nil
    }

    public enum InlineWaitReason: Equatable, Sendable {
        case manual, emptyFieldRequired, clickField, draftUnavailable, afterSend, dismissed
    }

    /// Read on demand when the menu opens. Reuse the same checks as an
    /// automatic request without scheduling a capture or changing its timing.
    public var inlineWaitReason: InlineWaitReason? {
        guard case .watching = status, config.isEnabled, let field = activeSnapshot,
              !isBusy, !awaitingDebounce, !isDetailsOpen, !isGhostVisible,
              pendingManualCopyReply == nil else { return nil }
        if !field.canSuggestInline {
            if !config.conversation.continueWhileTyping { return .emptyFieldRequired }
            return field.hasKeyboardFocus ? .draftUnavailable : .clickField
        }
        if !config.conversation.automaticSuggestions { return .manual }
        if waitingForIncoming(field) { return .afterSend }
        if let dismissedFingerprint, dismissedFingerprint == fingerprint(field) { return .dismissed }
        return nil
    }

    public private(set) var showingTemporaryReply = false
    private var previewTask: Task<Void, Never>?
    private var waitingForProvider = false
    private var unavailablePreviewHash: String?
    private var canUseDisplayedReplies: Bool {
        !isCheckingPage && !isInserting && (!isGenerating || showingTemporaryReply)
    }

    private func endCapture() {
        pageCheck = .idle
        if isCapturing { isCapturing = false }
    }

    public struct SendOrigin: Sendable, Equatable {
        let focus: UUID
        let incoming: String?
    }

    public var draftOrigin: SendOrigin? {
        guard let field = activeSnapshot, !field.isEmpty, field.hasKeyboardFocus else { return nil }
        return SendOrigin(focus: field.focusToken, incoming: history.incomingID)
    }

    /// These rich text editors need the user's accepting key to deliver an input event.
    public var usesEditorInput: Bool {
        (activeApp == .instagram || activeApp == .discord) && activeSnapshot?.axRole == "AXTextArea"
    }

    public var activeGhostText: String? {
        // Keep the existing unfocused preview drawable across a focus change.
        // Its keyboard tokens still require a completed check.
        guard isGhostVisible, config.maxGhostTextCharacters > 0, canUseDisplayedReplies ||
                (showingTemporaryReply && isCheckingPage && activeSnapshot?.hasKeyboardFocus == false),
              bundleGenerationID == currentGenerationID,
              activeSnapshot?.canSuggestInline == true,
              let suggestions = currentBundle?.suggestions,
              suggestions.indices.contains(selectedSuggestionIndex)
        else { return nil }
        let text = suggestions[selectedSuggestionIndex].text
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    public var activeDisplayedToken: DisplayedSuggestionToken? {
        guard isGhostVisible else { return nil }
        return displayedToken(forSuggestionAt: selectedSuggestionIndex)
    }

    public func displayedToken(forSuggestionAt index: Int) -> DisplayedSuggestionToken? {
        guard canUseDisplayedReplies else { return nil }
        return bundleToken(at: index)
    }

    private func bundleToken(at index: Int) -> DisplayedSuggestionToken? {
        guard bundleGenerationID == currentGenerationID,
              let snapshot = activeSnapshot,
              snapshot.hasKeyboardFocus,
              snapshot.canSuggestInline,
              let suggestions = currentBundle?.suggestions,
              suggestions.indices.contains(index)
        else { return nil }
        let suggestion = suggestions[index]
        guard !suggestion.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return DisplayedSuggestionToken(
            generationID: bundleGenerationID,
            suggestionID: suggestion.id,
            text: suggestion.text,
            focusToken: snapshot.focusToken
        )
    }

    /// Returns all currently valid suggestion tokens (indexed 0..<count) for atomic snapshotting in `KeyboardInterceptor`.
    public var currentDisplayedTokens: [DisplayedSuggestionToken] {
        guard canUseDisplayedReplies,
              bundleGenerationID == currentGenerationID,
              let snapshot = activeSnapshot,
              snapshot.hasKeyboardFocus,
              snapshot.canSuggestInline,
              let suggestions = currentBundle?.suggestions
        else { return [] }
        return suggestions.map {
            DisplayedSuggestionToken(
                generationID: bundleGenerationID,
                suggestionID: $0.id,
                text: $0.text,
                focusToken: snapshot.focusToken
            )
        }
    }

    public func setPermissionsRequired(accessibility: Bool, screenRecording: Bool) {
        if !accessibility || !screenRecording {
            let required = AutospeakStatus.permissionsRequired(accessibility: accessibility, screenRecording: screenRecording)
            guard status != required || activeSnapshot != nil else { return }
            clearMemory()
            status = required
        } else if case .permissionsRequired = status {
            status = config.isEnabled ? .idle : .paused
        }
    }

    private let backend: any SuggestionBackend
    private let localBackend: (any SuggestionBackend)?
    private let capturer: any WindowContextCapturing
    private let inserter: any TextInserting
    private let wallClock: @Sendable () -> Date
    private let clock: @Sendable () -> Date
    private let privacy = PrivacyGuard()
    private var detector = ChangeDetector()
    private var history = ConversationHistory()
    private var verifyCurrentPage: (@Sendable () async -> Bool)?
    private var dismissedFingerprint: String?
    // A Return is tentative until the draft clears or the sent row appears.
    private var pendingSend: (incoming: String?, confirmBy: Date)?
    // Confirmed answers stay quiet while the same editor remains active,
    // even after the optional cross-app cache has expired.
    private var activeAnswers: [String] = []
    // A virtualized list can replace the last incoming row with just the
    // sent bubble. Only the immediately preceding read can bridge this gap.
    private struct IncomingTail {
        let focus: UUID
        let incoming: String
        let sentAt: Date?
        let seenIDs: Set<Int>
        let expires: Date

        func precedes(_ sent: ChatMessage) -> Bool {
            if let sentAt, let date = sent.sentAt, date < sentAt { return false }
            if let id = sent.id, seenIDs.contains(id.hashValue) { return false }
            return true
        }
    }
    private var incomingTail: IncomingTail?
    // Readback can finish after the user has left the editor. Only its own
    // generation can finish the pending edit or offer a manual copy.
    private var insertingGeneration: UInt64?
    private var isInserting: Bool { insertingGeneration != nil }
    private var consecutiveFailures = 0
    private var inlineFailures = AutomaticReplyFailures()
    private var failedInput: AutomaticReplyFailures.Key?
    public var showingLocalFallback: Bool {
        failedInput?.onDevice == false && lastErrorMessage != nil && isGhostVisible && !isGenerating && !showingTemporaryReply
    }
    private var retryBackendAt = Date.distantPast
    private var retryLocalAt = Date.distantPast
    private var automaticRetryDate: Date { config.usesLocalModel ? retryLocalAt : retryBackendAt }
    var waitForProviderSlot: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// A foreground preview has no CLI cost. It still waits for the selected
    /// typing pause, and the primary request keeps its original start time.
    private func automaticTiming(at now: Date, fingerprint: String) -> (timing: AutospeakConfig, providerDeadline: Date?) {
        var timing = config
        if timing.usesLocalModel {
            timing.minimumRequestIntervalSeconds = 0
            timing.debounceSeconds = config.conversation.localTypingDelay
        } else if config.temporaryLocalReplies, localBackend != nil, unavailablePreviewHash != fingerprint,
                  contextSummary?.isScreenText == false,
                  now >= retryLocalAt {
            let deadline = detector.nextProviderStart(config)
            if deadline > now, deadline.timeIntervalSince(now) <= min(120, config.minimumRequestIntervalSeconds),
               canStartOptionalLocalWork {
                timing.minimumRequestIntervalSeconds = 0
                return (timing, deadline)
            }
        }
        return (timing, nil)
    }
    // Try the current reply first. Earlier draft endings stay in the bounded cache.
    private var typingCandidates: (focus: UUID, transcript: String, entry: Cached)?
    // One empty editor only. This avoids another window capture after Backspace.
    private var emptyAppearance: (snapshot: FocusedComposerSnapshot, patch: CGImage, expires: Date)?
    // Never retain a draft to match the appearance. The focus check above
    // and the current conversation own this swatch, even during a slow request.
    private var draftAppearance: (focus: UUID, window: CGRect, patch: CGImage, expires: Date)?
    private var transcript = ""
    private var bundleTranscriptFingerprint: String?
    private var reusedDraftEpoch: UInt64?
    private var nextAllowedCaptureAt: Date = .distantPast
    private var nextDraftRead: Date = .distantPast
    private var activeOperationTask: Task<Void, Never>?
    private let prepared: PreparedReplies
    private var interruptedReply: (ticket: PreparedReplies.Ticket, choices: SuggestionBundle)?
    private var preparationEnabled: Bool
    private static func canPrepare(_ config: AutospeakConfig) -> Bool {
        config.isEnabled && config.conversation.automaticSuggestions && config.conversation.prepareRecentReplies
    }
    var allowsLocalPreparation: () -> Bool = {
        !ProcessInfo.processInfo.isLowPowerModeEnabled &&
        ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
    private var underMemoryPressure = false
    private var canStartOptionalLocalWork: Bool { !underMemoryPressure && allowsLocalPreparation() }
    // Keep the opaque chat and base revision separate so a changed turn
    // evicts all its old draft variants without affecting other chats.
    private struct CacheKey: Hashable {
        let chat: String
        let revision: String
        let input: String
    }

    // A completed automatic reply whose final read was interrupted. This is
    // separate from display, draft and prepared replies until a full read
    // verifies the same field and the exact original rows.
    private struct UnverifiedReply {
        let key: CacheKey
        let focus: UUID
        let page: ConversationHistory.CheckedPage
        let expires: Date
        let attempt: AutomaticReplyFailures.Key
        let suggestions: [ReplySuggestion]
        let ticket: PreparedReplies.Ticket?
        let rejoined: Bool
    }
    private var unverifiedReply: UnverifiedReply?
    public var awaitingReplyVerification: Bool { unverifiedReply != nil }

    /// Unseen on-device endings for the visible field only. A manual CLI
    /// refresh always reads the page again, even when it can skip inference.
    private struct LocalAlternatives {
        let key: CacheKey
        let focus: UUID
        let page: ConversationHistory.CheckedPage
        let expires: Date
        var choices: [ReplySuggestion] = []
        var refresh: LocalReply.Refresh?
        private(set) var seen = Set<Int>()

        mutating func exclude(_ shown: ReplySuggestion) {
            // Stop caching rather than recycling a choice on a long burst.
            guard seen.count < 32 else { choices = []; return }
            seen.insert(ReplyFilter.identity(shown.text).hashValue)
            choices.removeAll { seen.contains(ReplyFilter.identity($0.text).hashValue) }
        }

        mutating func replace(with replies: [ReplySuggestion]) {
            guard seen.count < 32 else { choices = []; return }
            choices = replies.prefix(3).filter { !seen.contains(ReplyFilter.identity($0.text).hashValue) }
        }
    }
    private var localAlternatives: LocalAlternatives?

    private func rememberAlternatives(_ choices: [ReplySuggestion], for snapshot: FocusedComposerSnapshot,
                                      fingerprint: String) {
        guard !underMemoryPressure, !choices.isEmpty, config.temporaryLocalReplies, !config.refreshesOnDevice,
              !isDetailsOpen, let page = history.checkedPage, let end = history.validThrough,
              !waitingForIncoming(snapshot) else { localAlternatives = nil; return }
        let remaining = end.timeIntervalSince(wallClock())
        guard remaining > 0 else { localAlternatives = nil; return }
        let key = bundleCacheKey(for: snapshot, transcriptFingerprint: fingerprint)
        let now = clock()
        if localAlternatives?.key != key || localAlternatives?.focus != snapshot.focusToken ||
            localAlternatives?.page != page || (localAlternatives?.expires ?? .distantPast) <= now {
            localAlternatives = .init(key: key, focus: snapshot.focusToken, page: page,
                                      expires: now.addingTimeInterval(min(30, remaining)))
        }
        localAlternatives?.replace(with: choices)
    }

    private func markDisplayed(_ choice: ReplySuggestion?) {
        guard let choice, localAlternatives != nil else { return }
        localAlternatives?.exclude(choice)
    }

    private struct DraftOrigin {
        let focus: UUID
        let bytes: Int
        let input: String

        // Never restore text that the user deleted from the original draft.
        // Reconstruct the prefix from the live editor.
        func prefix(in draft: String, revision: String) -> String? {
            guard bytes <= draft.utf8.count,
                  let boundary = String.Index(draft.utf8.index(draft.utf8.startIndex, offsetBy: bytes), within: draft)
            else { return nil }
            let prefix = String(draft[..<boundary])
            guard ChangeDetector.fingerprint(revision + "\u{0}" + prefix) == input else { return nil }
            return prefix
        }
    }

    private struct Cached {
        let bundle: SuggestionBundle
        var expires: Date
        let draft: DraftOrigin?
        let epoch: UInt64

        func replies(extending text: String, revision: String) -> DraftCompletion.Candidates? {
            let beginning: String
            if let draft {
                guard let prefix = draft.prefix(in: text, revision: revision) else { return nil }
                beginning = prefix
            } else {
                beginning = ""
            }
            return .init(bundle: bundle, beginning: beginning, prefix: .init(text))
        }
    }
    private var cachedBundles: [CacheKey: Cached] = [:]
    private var cachedBundleOrder: [CacheKey] = []
    // Don't regenerate the same rule-based reply while a failed refresh
    // is waiting for a model retry. A different draft or turn can use rules.
    private var failedRefresh: CacheKey?
    private static let maxCachedBundles = 8

    public init(
        config: AutospeakConfig = .init(),
        backend: any SuggestionBackend,
        localBackend: (any SuggestionBackend)? = nil,
        capturer: any WindowContextCapturing,
        inserter: any TextInserting,
        clock: (@Sendable () -> Date)? = nil,
        schedulingClock: (@Sendable () -> Date)? = nil
    ) {
        self.config = config
        self.backend = backend
        self.localBackend = localBackend
        self.capturer = capturer
        self.inserter = inserter
        // A supplied test clock drives both timelines unless overridden.
        // User changes to the system date affect only message selection.
        let elapsed = ElapsedClock()
        self.wallClock = clock ?? { Date() }
        self.clock = schedulingClock ?? clock ?? { elapsed.now }
        self.prepared = PreparedReplies(clock: self.clock)
        self.preparationEnabled = Self.canPrepare(config)
        status = config.isEnabled ? .idle : .paused
    }

    // A key event can dismiss the ghost before the editor reports its new
    // value. A second reset must not publish every already-cleared field again.
    private func revokeCurrentBundle(keepingRefresh: Bool = false) {
        if !keepingRefresh { localAlternatives = nil }
        showingTemporaryReply = false
        if currentBundle != nil { currentBundle = nil }
        if bundleGenerationID != 0 { bundleGenerationID = 0 }
        bundleTranscriptFingerprint = nil
        reusedDraftEpoch = nil
        if selectedSuggestionIndex != 0 { selectedSuggestionIndex = 0 }
        if isGhostVisible { isGhostVisible = false }
        if previewedTruncatedSuggestion != nil { previewedTruncatedSuggestion = nil }
    }

    private func invalidate(conversationKey: String? = nil) {
        unverifiedReply = nil
        stopLocalPreview()
        prepared.interruptForeground()
        nextDraftRead = .distantPast
        if let conversationKey {
            detector.onConversationChanged(conversationKey)
        } else {
            detector.invalidate()
        }
        currentGenerationID = detector.generationID
        activeOperationTask?.cancel()
        activeOperationTask = nil
        endCapture()
        if isGenerating { isGenerating = false }
        if awaitingDebounce { awaitingDebounce = false }
        updateStatus()
    }

    private func dismiss(conversationKey: String? = nil, keepingReadback: Bool = false) {
        if !keepingReadback { insertingGeneration = nil }
        failedInput = nil
        invalidate(conversationKey: conversationKey)
        transcript = ""
        revokeCurrentBundle()
        if isDetailsOpen { isDetailsOpen = false }
        if lastErrorMessage != nil { lastErrorMessage = nil }
        if latestComposerPatch != nil { latestComposerPatch = nil }
        if pendingManualCopyReply != nil { pendingManualCopyReply = nil }
    }

    public func clearMemory() {
        inlineFailures = AutomaticReplyFailures()
        interruptedReply = nil
        prepared.clear()
        clearActiveConversation()
    }

    /// A successful repair lets the ordinary foreground poll try again.
    /// Never start inference or revive a dismissed suggestion from Settings.
    public func localModelVerified() {
        unavailablePreviewHash = nil
        resumeAfterRepair(.localModel)
    }

    public func providerVerified(_ checked: AutospeakConfig, signedIn: Bool) {
        guard checked.provider == config.provider, checked.providerExecutable == config.providerExecutable else { return }
        resumeAfterRepair(signedIn ? .signIn : .executable)
    }

    private func resumeAfterRepair(_ repair: AutomaticReplyFailures.Repair) {
        let recovered = inlineFailures.recover(repair)
        guard !recovered.isEmpty else { return }
        if repair == .localModel {
            retryLocalAt = .distantPast
        } else {
            retryBackendAt = .distantPast
            consecutiveFailures = 0
        }
        if let failedInput, recovered.contains(failedInput), !isDetailsOpen {
            self.failedInput = nil
            lastErrorMessage = nil
            if !isBusy { updateStatus() }
        }
    }

    /// A brief accessibility gap still revokes the panel, keyboard tokens,
    /// requests and history immediately. The tracker keeps the old element
    /// for at most one second and discards this reply on any other target.
    public func interruptVisibleEditor() {
        guard !isDetailsOpen, isGhostVisible,
              !isGenerating, let snapshot = activeSnapshot, let bundle = currentBundle,
              bundleGenerationID == currentGenerationID, bundleTranscriptFingerprint == history.textFingerprint,
              let ticket = ticket(for: snapshot, restoringEditor: true),
              bundle.suggestions.indices.contains(selectedSuggestionIndex) else { clearMemory(); return }
        var choices = bundle.suggestions
        if selectedSuggestionIndex != 0 { choices.insert(choices.remove(at: selectedSuggestionIndex), at: 0) }
        clearMemory()
        interruptedReply = (ticket, SuggestionBundle(suggestions: choices))
    }

    public func discardInterruptedReply() { interruptedReply = nil }

    /// A private or excluded window may appear between the old app's
    /// deactivation and the first focus notification from the next app.
    public func discardPreparedReplies() {
        // A privacy boundary can also be detected inside a final read.
        // Cancel that generation before it can restore or display its result.
        if activeSnapshot != nil || isBusy {
            clearMemory()
            return
        }
        inlineFailures = AutomaticReplyFailures()
        unverifiedReply = nil
        localAlternatives = nil
        interruptedReply = nil
        incomingTail = nil
        prepared.clear()
    }

    public func setMemoryPressure(_ elevated: Bool) {
        underMemoryPressure = elevated
        if elevated { releaseUnusedMemory() }
    }

    /// Release optional caches under memory pressure. Do not invalidate a
    /// visible reply, an active draft, the current history or a foreground job.
    public func releaseUnusedMemory() {
        unverifiedReply = nil
        localAlternatives = nil
        interruptedReply = nil
        prepared.trim()
        cachedBundles.removeAll()
        cachedBundleOrder.removeAll()
        emptyAppearance = nil
        draftAppearance = nil
    }

    /// Only for an ordinary app switch. A denied field, permission change,
    /// pause, explicit clear or loss of the verified target still clears all.
    public func leaveForAnotherApp() {
        interruptedReply = nil
        if preparationEnabled { prepareOnDeparture() } else { prepared.clear() }
        clearActiveConversation()
    }

    private func prepareOnDeparture() {
        if showingTemporaryReply, isGenerating, isGhostVisible, !isDetailsOpen,
           bundleGenerationID == currentGenerationID, bundleTranscriptFingerprint == history.textFingerprint,
           let snapshot = activeSnapshot, let ticket = ticket(for: snapshot) {
            prepared.leave(preview: currentBundle?.suggestions, verifiedFor: ticket)
        } else {
            prepared.leave()
        }
        // A quick glance can end before the configured delay elapses.
        // Use only the verified text already in hand, never another capture.
        // The selected cloud backend is never called by this path.
        guard config.usesLocalModel, let localBackend, awaitingDebounce, !isBusy, !isDetailsOpen,
              let snapshot = activeSnapshot, let app = activeApp, let entry = ticket(for: snapshot),
              !inlineFailures.blocks(.init(chat: entry.chat, input: history.textFingerprint, onDevice: true), at: clock()),
              !prepared.mayRestore(chat: entry.chat), currentBundle == nil, dismissedFingerprint == nil,
              nextDeadline < entry.expires, canStartOptionalLocalWork else { return }
        let delay = nextRequestDelay
        guard delay <= config.conversation.localEmptyDelay else { return }
        let request = SuggestionRequest(
            generationID: currentGenerationID, app: app, windowTitle: "", ocrTranscript: transcript,
            contextCharacterLimit: config.conversation.characterLimit, draftPrefix: nil, mode: .ambientGhost,
            personaStyle: config.personaStyle, voice: config.conversation.matchMyStyle ? history.voice : nil,
            hasSpeakerLabels: true, targetMedia: history.turns.last?.media
        )
        let attempt = AutomaticReplyFailures.Key(chat: entry.chat, input: entry.revision, onDevice: true)
        _ = prepared.start(entry, provider: localBackend, request: request, localDelay: .seconds(delay),
                           permitsBackgroundStart: { [weak self] in self?.canStartOptionalLocalWork == true },
                           onAwayFailure: { [weak self] in self?.recordAwayFailure($0, for: attempt) }) { [weak self] in
            self?.localModelRequestCount += 1
        }
    }

    private func clearActiveConversation() {
        if activeSnapshot != nil { activeSnapshot = nil }
        if activeApp != nil { activeApp = nil }
        nextAllowedCaptureAt = .distantPast
        cachedBundles.removeAll()
        cachedBundleOrder.removeAll()
        history = ConversationHistory()
        failedRefresh = nil
        unavailablePreviewHash = nil
        verifyCurrentPage = nil
        if personalMessageCount != 0 { personalMessageCount = 0 }
        if contextSummary != nil { contextSummary = nil }
        typingCandidates = nil
        emptyAppearance = nil
        draftAppearance = nil
        dismissedFingerprint = nil
        pendingSend = nil
        activeAnswers.removeAll()
        incomingTail = nil
        detector.reset()
        dismiss()
        memoryClearEpoch &+= 1
    }

    private func rememberTyping(_ cached: Cached, for snapshot: FocusedComposerSnapshot) {
        guard config.conversation.continueWhileTyping else { return }
        var entry = cached
        entry.expires = min(entry.expires, clock().addingTimeInterval(30))
        typingCandidates = (snapshot.focusToken, history.textFingerprint, entry)
    }

    private func clearDraftReplies(through epoch: UInt64 = .max) {
        if let candidates = typingCandidates, candidates.entry.epoch <= epoch { typingCandidates = nil }
        cachedBundleOrder.removeAll { key in
            guard let cached = cachedBundles[key], cached.draft != nil, cached.epoch <= epoch else { return false }
            cachedBundles.removeValue(forKey: key)
            return true
        }
    }

    private func storeCachedBundle(_ bundle: SuggestionBundle, for cacheKey: CacheKey, snapshot: FocusedComposerSnapshot) {
        typingCandidates = nil
        guard !bundle.suggestions.isEmpty else { return }
        // Draft entries contain only endings. Bind them to this exact field for a short edit burst.
        let draft = snapshot.draft.map { DraftOrigin(focus: snapshot.focusToken, bytes: $0.utf8.count, input: cacheKey.input) }
        let entry = Cached(bundle: .init(suggestions: bundle.suggestions),
                           expires: clock().addingTimeInterval(draft == nil ? PreparedReplies.lifetime : 30),
                           draft: draft, epoch: memoryClearEpoch)
        rememberTyping(entry, for: snapshot)
        cachedBundles[cacheKey] = entry
        cachedBundleOrder.removeAll { $0 == cacheKey }
        cachedBundleOrder.append(cacheKey)
        while cachedBundleOrder.count > (underMemoryPressure ? 1 : Self.maxCachedBundles) {
            let evicted = cachedBundleOrder.removeFirst()
            cachedBundles.removeValue(forKey: evicted)
        }
    }

    private func conversationID(for snapshot: FocusedComposerSnapshot) -> String {
        detector.keyHash ?? ChangeDetector.fingerprint(key(snapshot))
    }

    private func bundleCacheKey(for snapshot: FocusedComposerSnapshot, transcriptFingerprint: String) -> CacheKey {
        CacheKey(chat: conversationID(for: snapshot), revision: history.textFingerprint, input: transcriptFingerprint)
    }

    private func discardSupersededReplies(in chat: String, refreshing: Bool = false) {
        guard refreshing || !transcript.isEmpty || history.latestIsOutgoing else { return }
        let revision = history.textFingerprint
        if refreshing || typingCandidates?.transcript != revision { typingCandidates = nil }
        let sent = history.latestIsOutgoing
        cachedBundleOrder.removeAll { key in
            guard key.chat == chat, refreshing || key.revision != revision || (sent && key.input == revision) else { return false }
            cachedBundles.removeValue(forKey: key)
            return true
        }
    }

    public func pause() { config.isEnabled = false }
    public func resume() { config.isEnabled = true }

    /// A normally silent check must publish its completion if the app removed
    /// the visible reply while waiting. The next focus event may be coalesced.
    public func inlineReplyWillHide() {
        if pageCheck == .polling, isGhostVisible, !isCapturing { isCapturing = true }
    }

    /// Reposition the current reply without replacing it or restarting the page timer.
    public func moveVisibleDraftCaret(to snapshot: FocusedComposerSnapshot) -> Bool {
        guard !isBusy, !isDetailsOpen, config.isEnabled, config.conversation.continueWhileTyping,
              activeGhostText != nil, snapshot.movedDraftCaret(from: activeSnapshot) else { return false }
        activeSnapshot = snapshot
        return true
    }

    public func canKeepPreview(whenFocusing snapshot: FocusedComposerSnapshot) -> Bool {
        snapshot.focusesPreview(activeSnapshot) && !isDetailsOpen && activeGhostText != nil
    }

    /// Load the model after an explicit first-run selection. No chat or draft
    /// is read, and cloud tools and temporary previews stay idle.
    public var shouldLoadLocalModelAfterSetup: Bool {
        config.isEnabled && config.usesLocalModel && config.conversation.automaticSuggestions &&
        localBackend != nil && !config.enabledApps.isEmpty && canStartOptionalLocalWork
    }

    /// Overlap startup with the first read when the selected style needs
    /// the model. Give instant replies and prepared results first refusal.
    public var shouldPrewarmLocalModel: Bool {
        guard interruptedReply == nil, config.canPrewarmLocalWorker,
              let snapshot = activeSnapshot, snapshot.canSuggestInline, currentBundle == nil,
              !config.conversation.instantSuggestions || config.personaStyle == .custom || awaitingDebounce,
              !waitingForIncoming(snapshot), clock() >= retryLocalAt,
              canStartOptionalLocalWork else { return false }
        return !prepared.mayRestore(chat: conversationID(for: snapshot))
    }

    public func handleFocusUpdate(_ snapshot: FocusedComposerSnapshot?) async {
        guard let snapshot, let app = allowedApp(for: snapshot), safeDraft(snapshot.draft) else {
            clearMemory()
            return
        }
        let old = activeSnapshot
        if let interruptedReply, !snapshot.isEmpty || snapshot.draft != nil ||
            interruptedReply.ticket.expires <= clock() ||
            interruptedReply.ticket.chat != ChangeDetector.fingerprint(key(snapshot)) {
            self.interruptedReply = nil
        }
        if old == snapshot && activeApp == app { return }
        if snapshot.focusesPreview(old), !isDetailsOpen, isGenerating || (awaitingDebounce && !isCapturing) {
            // Focusing the selected, empty chat doesn't change the model input.
            // Disarm an already visible local reply until the new focus and
            // transcript have been checked. Leave the primary request running.
            let verifyPreview = showingTemporaryReply && isGhostVisible && !isCapturing
            // A notification for the unfocused editor cannot verify this one.
            if case .pendingReply = pageCheck { pageCheck = .idle }
            activeSnapshot = snapshot
            verifyCurrentPage = nil
            if verifyPreview { await checkIncomingWhileGenerating() }
            return
        }
        if canKeepPreview(whenFocusing: snapshot) {
            // Verify the messages before the preview can acquire a Tab token.
            // The existing pixels can remain while the read is in flight.
            activeSnapshot = snapshot
            if activeApp != app { activeApp = app }
            await runOperation(.ambientGhost, force: false)
            return
        }
        let changed = old?.focusToken != snapshot.focusToken ||
            old?.bundleIdentifier != snapshot.bundleIdentifier ||
            old?.windowTitle != snapshot.windowTitle ||
            old?.browserURL != snapshot.browserURL ||
            old?.windowID != snapshot.windowID ||
            old?.processID != snapshot.processID ||
            old?.windowFrameAX != snapshot.windowFrameAX ||
            old?.inputFrameAX != snapshot.inputFrameAX ||
            old?.contentFrameAX != snapshot.contentFrameAX ||
            old?.axRole != snapshot.axRole ||
            old?.placeholderValue != snapshot.placeholderValue
        let newConversation = changed && (old?.focusToken != snapshot.focusToken || old.map(key) != key(snapshot))
        if newConversation {
            if preparationEnabled, let old, key(old) != key(snapshot) { prepareOnDeparture() }
            activeAnswers.removeAll()
            history = ConversationHistory()
            unavailablePreviewHash = nil
            pendingSend = nil
            incomingTail = nil
            if personalMessageCount != 0 { personalMessageCount = 0 }
            if contextSummary != nil { contextSummary = nil }
            clearDraftReplies()
            emptyAppearance = nil
            draftAppearance = nil
        }
        if changed { verifyCurrentPage = nil }
        activeSnapshot = snapshot
        if activeApp != app { activeApp = app }
        if let send = pendingSend, snapshot.isEmpty {
            if clock() >= send.confirmBy { pendingSend = nil }
            else if let incoming = send.incoming {
                pendingSend = nil
                confirmAnswer(incoming, chat: conversationID(for: snapshot))
            }
        }
        let edited = old?.isEmpty != snapshot.isEmpty || !snapshot.hasSameDraft(as: old)
        if changed || edited || old?.hasKeyboardFocus != snapshot.hasKeyboardFocus {
            if newConversation || edited {
                dismissedFingerprint = nil
                failedRefresh = nil
            }
            // Edits invalidate the generation and debounce candidate, but the
            // window and chat identity still have the same opaque digest.
            if !newConversation { detector.restartDebounce() }
            // The accepted text can change the value and wrap the input before
            // readback. A send, cleared field or explicit dismissal ends it.
            let cleared = old?.isEmpty == false && snapshot.isEmpty
            dismiss(conversationKey: newConversation ? key(snapshot) : nil,
                    keepingReadback: !newConversation && snapshot.hasKeyboardFocus && !cleared)
            nextAllowedCaptureAt = .distantPast
            prepareDraftRead(snapshot)
            memoryClearEpoch &+= 1
        }
    }

    /// Consult only the current chat to decide when to read again. Nothing can
    /// be displayed, accepted or sent until that read verifies the actual draft.
    private func prepareDraftRead(_ snapshot: FocusedComposerSnapshot) {
        guard config.conversation.automaticSuggestions,
              config.conversation.continueWhileTyping, contextSummary != nil,
              snapshot.canSuggestInline, let draft = snapshot.draft,
              (config.usesLocalModel ? config.conversation.localTypingDelay : config.debounceSeconds) > 0,
              !canReuseTypingCandidates else { return }
        let now = clock()
        let hash = fingerprint(snapshot)
        let timing = automaticTiming(at: now, fingerprint: hash).timing
        let cacheKey = bundleCacheKey(for: snapshot, transcriptFingerprint: hash)
        guard cachedBundles[cacheKey] == nil,
              InstantSuggestions.suggest(in: history, draft: draft, config: config) == nil else { return }
        detector.beginDraft(hash, now: now, config: timing)
        nextDraftRead = now.addingTimeInterval(min(timing.debounceSeconds, config.conversation.checkInterval))
    }

    private func key(_ snapshot: FocusedComposerSnapshot) -> String {
        let parts = [snapshot.bundleIdentifier.lowercased(), snapshot.windowTitle, snapshot.browserURL ?? "",
                     String(snapshot.windowID ?? 0), String(snapshot.processID)]
        return parts.map { "\($0.utf8.count):\($0)" }.joined()
    }

    /// Require a fresh sender-aware read, a stable route or Messages title,
    /// and an unanswered incoming turn. Never transfer draft completions or OCR.
    private func ticket(for snapshot: FocusedComposerSnapshot, readingForDraft: Bool = false,
                        restoringEditor: Bool = false) -> PreparedReplies.Ticket? {
        guard preparationEnabled || restoringEditor, snapshot.windowID != nil,
              snapshot.processID > 0, let app = activeApp, history.incomingID != nil,
              !history.latestIsOutgoing, history.turns.last?.author.isIncoming == true,
              let checked = history.checkedPage, let end = history.validThrough, !transcript.isEmpty,
              !transcript.contains("[REDACTED]") else { return nil }
        let remaining = end.timeIntervalSince(wallClock())
        guard remaining > 0 else { return nil }
        if readingForDraft {
            guard config.conversation.continueWhileTyping, snapshot.draft != nil,
                  let incoming = history.incomingID, !answered(incoming, in: snapshot),
                  pendingSend == nil else { return nil }
        } else {
            guard snapshot.isEmpty, snapshot.draft == nil, !waitingForIncoming(snapshot) else { return nil }
        }
        switch app {
        case .messages:
            guard !snapshot.windowTitle.isEmpty, snapshot.windowTitle.lowercased() != "messages" else { return nil }
        case .discord, .instagram:
            guard let url = snapshot.browserURL, let route = PrivacyGuard.canonicalHTTPSOriginAndSegments(from: url),
                  route.segments.count >= 3, !route.segments[2].isEmpty else { return nil }
            if app == .discord {
                guard route.host == "discord.com" || route.host.hasSuffix(".discord.com"), route.segments[0] == "channels" else { return nil }
            } else {
                guard route.host == "instagram.com" || route.host == "www.instagram.com",
                      route.segments[0] == "direct", route.segments[1] == "t" else { return nil }
            }
        default: return nil
        }
        return .init(chat: conversationID(for: snapshot), revision: history.textFingerprint,
                     expires: clock().addingTimeInterval(min(remaining, restoringEditor ? 1 : PreparedReplies.lifetime)),
                     checkedPage: checked)
    }

    /// Settings changes clear the active field. Each live read must still
    /// establish the current target independently of this classification.
    private func allowedApp(for snapshot: FocusedComposerSnapshot) -> SupportedChatApp? {
        if let activeApp, let activeSnapshot, PrivacyGuard.sameEligibility(snapshot, activeSnapshot) { return activeApp }
        guard case .allow(let app) = privacy.evaluate(snapshot: snapshot, config: config) else { return nil }
        return app
    }

    private func safeDraft(_ draft: String?) -> Bool {
        guard let draft else { return true }
        if let checked = activeSnapshot?.draft, checked.utf8.elementsEqual(draft.utf8) { return true }
        return DraftCompletion.canComplete(draft)
    }

    private func matchesLiveFocus(_ snapshot: FocusedComposerSnapshot, requireInlineTarget: Bool) -> Bool {
        // A nonempty editor still owns Return and the release of a rewritten
        // Tab when draft completions are off. Gate the request, not the focus.
        guard snapshot.draft == nil || config.conversation.continueWhileTyping && safeDraft(snapshot.draft) else { return false }
        guard let revalidator = focusRevalidator else { return true }
        guard let live = revalidator(), allowedApp(for: live) != nil, safeDraft(live.draft) else { return false }
        if requireInlineTarget && !live.canSuggestInline { return false }
        return live.matchesFocusTarget(snapshot)
    }

    public func pollCaptureIfNeeded(incomingHint: Bool = false) async {
        guard needsInlineCheck, !isBusy, !isDetailsOpen else { return }
        let now = clock()
        if let reply = unverifiedReply, reply.expires <= now { unverifiedReply = nil }
        if let expiry = typingCandidates?.entry.expires, expiry <= now { typingCandidates = nil }
        if let expiry = emptyAppearance?.expires, expiry < now { emptyAppearance = nil }
        if let expiry = draftAppearance?.expires, expiry < now { draftAppearance = nil }
        if cachedBundles.values.contains(where: { $0.expires <= now }) {
            cachedBundles = cachedBundles.filter { $0.value.expires > now }
            cachedBundleOrder.removeAll { cachedBundles[$0] == nil }
        }
        guard now >= nextAllowedCaptureAt else { return }
        if !incomingHint && now < nextDraftRead {
            if !awaitingDebounce { awaitingDebounce = true }
            return
        }
        nextDraftRead = .distantPast
        if !isGhostVisible, now < automaticRetryDate && !config.conversation.instantSuggestions, interruptedReply == nil,
           activeSnapshot.map({ prepared.mayRestore(chat: conversationID(for: $0)) }) != true { return }
        // Once the first read has prepared the overlay, subsequent checks
        // only need to publish a changed result, including during typing.
        let quiet = isGhostVisible || contextSummary != nil
        await runOperation(.ambientGhost, force: false, quietCheck: quiet)
    }

    /// Some editors briefly detach the list of messages during layout without
    /// moving focus. Retry once for a visible reply or a completed reply
    /// awaiting verification. A changed post, including a sent reply, never waits.
    private func recheckInlineText(for snapshot: FocusedComposerSnapshot, generation: UInt64,
                                   finishing fingerprint: String? = nil,
                                   needsPatch: Bool = false) async throws -> CapturedWindowContext {
        let check = pageCheck
        func read() async throws -> CapturedWindowContext {
            if needsPatch { return try await capturer.captureContext(for: snapshot, includePNGData: false) }
            return try await capturer.recheckText(for: snapshot)
        }
        func canRetry() -> Bool {
            guard !Task.isCancelled, pageCheck == check, generation == detector.generationID, !isDetailsOpen,
                  snapshot.matchesComposer(activeSnapshot) else { return false }
            if let fingerprint {
                guard isGenerating, isCapturing, self.fingerprint(snapshot) == fingerprint else { return false }
            } else if bundleGenerationID != generation || !isGhostVisible {
                return false
            }
            return matchesLiveFocus(snapshot, requireInlineTarget: true)
        }
        let missing: Result<CapturedWindowContext, AutospeakError>
        do {
            let fresh = try await read()
            guard fresh.page?.messages.isEmpty ?? fresh.transcript.isEmpty else { return fresh }
            missing = .success(fresh)
        } catch let error as AutospeakError {
            guard case .captureUnavailable = error else { throw error }
            missing = .failure(error)
        }
        guard canRetry(), let ticket = ticket(for: snapshot, restoringEditor: true) else { return try missing.get() }
        try await Task.sleep(for: .milliseconds(45))
        guard canRetry(), clock() < ticket.expires else { return try missing.get() }
        return try await read()
    }

    /// AX change notifications are hints. Only a verified change to the in-window
    /// transcript can cancel an in-flight model request.
    public func checkIncomingWhileGenerating() async {
        guard isGenerating, !isCapturing, !isDetailsOpen,
              let snapshot = activeSnapshot, config.conversation.automaticSuggestions || showingTemporaryReply else { return }
        let generation = currentGenerationID
        let check = PageCheck.pendingReply(focused: snapshot.hasKeyboardFocus)
        guard pageCheck == .idle else { return }
        pageCheck = check
        let verified = await verifyPendingReply(snapshot, generation: generation, check: check)
        guard generation == currentGenerationID, pageCheck == check else { return }
        pageCheck = .idle
        // A finishing model performs its own authoritative read. On failure,
        // only a completed check can make the fallback interactive.
        guard !isCapturing, isGhostVisible else { return }
        guard verified, !Task.isCancelled else {
            if waitingForProvider {
                resumePolling()
                return
            }
            revokeCurrentBundle()
            updateStatus()
            return
        }
        objectWillChange.send()
    }

    private func verifyPendingReply(_ snapshot: FocusedComposerSnapshot, generation: UInt64, check: PageCheck) async -> Bool {
        func stillPending() -> Bool {
            generation == currentGenerationID && snapshot.matchesComposer(activeSnapshot)
                && pageCheck == check && !isCapturing && !Task.isCancelled
        }
        guard matchesLiveFocus(snapshot, requireInlineTarget: true) else { return false }
        if await samePage(as: generation) {
            return stillPending() && matchesLiveFocus(snapshot, requireInlineTarget: true)
        }
        guard stillPending() else { return false }
        let previous = fingerprint(snapshot)
        let fresh: CapturedWindowContext
        do {
            fresh = try await recheckInlineText(for: snapshot, generation: generation)
        } catch {
            guard stillPending() else { return false }
            if case AutospeakError.privacyBlocked = error { clearMemory() }
            return false
        }
        guard stillPending(), matchesLiveFocus(snapshot, requireInlineTarget: true) else { return false }
        if ingest(fresh, for: snapshot) == previous { return true }
        invalidate()
        revokeCurrentBundle()
        detector.restartDebounce()
        RuntimeDiagnostics.record("Coordinator", "New message superseded the pending reply")
        return false
    }

    private func typingReplies(for snapshot: FocusedComposerSnapshot) -> DraftCompletion.Candidates? {
        guard config.conversation.continueWhileTyping, let candidates = typingCandidates,
              candidates.focus == snapshot.focusToken, candidates.transcript == history.textFingerprint,
              candidates.entry.expires > clock(), let draft = snapshot.draft else { return nil }
        return candidates.entry.replies(extending: draft, revision: candidates.transcript)
    }

    // A typo may have generated a different completion before it was corrected.
    // Try the most recent matching draft without extending its original lifetime.
    private func earlierEnding(for snapshot: FocusedComposerSnapshot, draft: String, now: Date)
        -> (replies: DraftCompletion.Candidates, epoch: UInt64)? {
        guard config.conversation.continueWhileTyping, !cachedBundleOrder.isEmpty else { return nil }
        let revision = history.textFingerprint
        let chat = conversationID(for: snapshot)
        let active = typingCandidates?.entry.draft?.input
        for key in cachedBundleOrder.reversed() where key.chat == chat && key.revision == revision && key.input != active {
            guard let cached = cachedBundles[key], let origin = cached.draft, origin.focus == snapshot.focusToken,
                  origin.bytes < draft.utf8.count, cached.expires > now,
                  let replies = cached.replies(extending: draft, revision: revision) else { continue }
            if replies.hasMatch { return (replies, cached.epoch) }
        }
        return nil
    }

    public var canReuseTypingCandidates: Bool {
        guard let snapshot = activeSnapshot, let draft = snapshot.draft else { return false }
        if typingReplies(for: snapshot)?.hasMatch == true { return true }
        return earlierEnding(for: snapshot, draft: draft, now: clock()) != nil
    }

    private func fingerprint(_ snapshot: FocusedComposerSnapshot) -> String {
        guard let draft = snapshot.draft else { return history.textFingerprint }
        return ChangeDetector.fingerprint(history.textFingerprint + "\u{0}" + draft)
    }

    private func retryFingerprint(_ snapshot: FocusedComposerSnapshot, exact: String) -> String {
        guard contextSummary?.isScreenText == true, snapshot.draft == nil else { return exact }
        return ChangeDetector.fingerprint(detector.stableScreenText(transcript))
    }

    // If the first read failed, bind the next successful read of the same
    // chat and draft before allowing any automatic tool request.
    private func unreadLocalRefresh(_ snapshot: FocusedComposerSnapshot) -> AutomaticReplyFailures.Key {
        .init(chat: conversationID(for: snapshot),
              input: "unread-" + (snapshot.draft.map(ChangeDetector.fingerprint) ?? ""), onDevice: true)
    }

    private func needsLocalRetry(_ snapshot: FocusedComposerSnapshot, hash: String, force: Bool, now: Date) -> Bool {
        guard config.refreshesOnDevice, !config.usesLocalModel, !inlineFailures.isEmpty else { return false }
        let unread = unreadLocalRefresh(snapshot)
        let key = AutomaticReplyFailures.Key(chat: unread.chat, input: retryFingerprint(snapshot, exact: hash), onDevice: true)
        if inlineFailures.blocks(unread, at: now) {
            inlineFailures.succeeded(unread)
            inlineFailures.requireExplicitRetry(key)
        }
        guard !force, inlineFailures.blocks(key, at: now) else { return false }
        if failedInput != key || lastErrorMessage == nil {
            lastErrorMessage = "Press ⌥R to retry on this Mac."
            failedInput = key
        }
        return true
    }

    private func delayRetry(onDevice: Bool) {
        if onDevice {
            retryLocalAt = clock().addingTimeInterval(5)
        } else {
            consecutiveFailures = min(consecutiveFailures + 1, 7)
            retryBackendAt = clock().addingTimeInterval(min(300, 5 * pow(2, Double(consecutiveFailures - 1))))
        }
    }

    private func recordAwayFailure(_ error: Error, for attempt: AutomaticReplyFailures.Key) {
        inlineFailures.failed(attempt, error: error)
        delayRetry(onDevice: attempt.onDevice)
    }

    private func waitingForIncoming(_ snapshot: FocusedComposerSnapshot) -> Bool {
        guard snapshot.isEmpty, snapshot.draft == nil else { return false }
        if history.latestIsOutgoing { return true }
        if let incoming = history.incomingID, answered(incoming, in: snapshot) { return true }
        guard let pendingSend, pendingSend.confirmBy > clock() else { return false }
        return pendingSend.incoming == nil || pendingSend.incoming == history.incomingID
    }

    private func answered(_ incoming: String, in snapshot: FocusedComposerSnapshot) -> Bool {
        activeAnswers.contains(incoming) ||
            (preparationEnabled && prepared.isAnswered(chat: conversationID(for: snapshot), incoming: incoming))
    }

    private func confirmAnswer(_ incoming: String, chat: String) {
        if !activeAnswers.contains(incoming) {
            if activeAnswers.count == PreparedReplies.capacity { activeAnswers.removeFirst() }
            activeAnswers.append(incoming)
        }
        if preparationEnabled { prepared.markAnswered(chat: chat, incoming: incoming) }
    }

    private func observeAnswer(on page: ConversationPage?, chat: String, focus: UUID, now: Date) {
        let previous = incomingTail
        incomingTail = nil
        if let send = pendingSend, send.confirmBy <= now ||
            (send.incoming != nil && history.incomingID != nil && history.incomingID != send.incoming) {
            pendingSend = nil
        }
        guard let page else { return }
        let rows = page.messages.suffix(ConversationHistory.rowLimit)
        if history.latestIsOutgoing {
            let answered: String
            if let incoming = history.incomingID {
                answered = incoming
            } else {
                guard let previous, previous.focus == focus, previous.expires > now,
                      !rows.contains(where: { $0.author.isIncoming }),
                      let sent = rows.last(where: { $0.author == .me }), previous.precedes(sent) else { return }
                answered = previous.incoming
            }
            confirmAnswer(answered, chat: chat)
            pendingSend = nil
        } else if let incoming = history.incomingID,
                  let last = rows.last(where: { $0.author == .me || $0.author.isIncoming }), last.author.isIncoming {
            // Ignore trailing status rows. Scrolling can also bring back
            // any older sent bubble, not just the one preceding this turn.
            // The page digest includes the presence and exact bytes of every ID.
            // A fresh read of an unchanged page can reuse the previous set.
            let seenIDs: Set<Int>
            if history.reusedPage, let previous, previous.focus == focus, previous.incoming == incoming {
                seenIDs = previous.seenIDs
            } else {
                seenIDs = Set(rows.lazy.compactMap { $0.id?.hashValue })
            }
            incomingTail = IncomingTail(focus: focus, incoming: incoming, sentAt: last.sentAt, seenIDs: seenIDs,
                                        expires: now.addingTimeInterval(PreparedReplies.lifetime))
        }
    }

    /// Apply the same time, size and redaction policy on first read, after generation and on Tab.
    @discardableResult
    private func ingest(_ capture: CapturedWindowContext, for snapshot: FocusedComposerSnapshot) -> String {
        let chat = conversationID(for: snapshot)
        let checked = preparationEnabled && contextSummary == nil ? prepared.checkedPage(for: chat) : nil
        let now = clock()
        let result = history.read(capture, identity: chat, now: wallClock(), settings: config.conversation,
                                  previouslyChecked: checked)
        if let localAlternatives, localAlternatives.page != history.checkedPage || localAlternatives.expires <= now {
            self.localAlternatives = nil
        }
        observeAnswer(on: capture.page, chat: chat, focus: snapshot.focusToken, now: now)
        if result.summary != contextSummary { contextSummary = result.summary }
        if personalMessageCount != history.voice.sampleCount { personalMessageCount = history.voice.sampleCount }
        transcript = result.text
        discardSupersededReplies(in: chat)
        if let patch = capture.composerBackgroundPatch {
            if latestComposerPatch !== patch { latestComposerPatch = patch }
            if capture.page != nil {
                let expires = clock().addingTimeInterval(30)
                if snapshot.isEmpty { emptyAppearance = (snapshot, patch, expires) }
                if config.conversation.continueWhileTyping {
                    draftAppearance = (snapshot.focusToken, snapshot.windowFrameAX, patch, expires)
                }
            }
        }
        let hash = fingerprint(snapshot)
        if let failedInput, failedInput.input != retryFingerprint(snapshot, exact: hash) || waitingForIncoming(snapshot) {
            self.failedInput = nil
            lastErrorMessage = nil
        }
        if preparationEnabled {
            prepared.observe(chat: chat, revision: history.latestIsOutgoing || history.checkedPage == nil ? nil : history.textFingerprint)
        }
        if !transcript.isEmpty, dismissedFingerprint != hash { dismissedFingerprint = nil }
        if unavailablePreviewHash != hash { unavailablePreviewHash = nil }
        if (transcript.isEmpty && snapshot.draft == nil) || (bundleTranscriptFingerprint != nil && bundleTranscriptFingerprint != hash) {
            detector.restartDebounce()
            revokeCurrentBundle()
        }
        verifyCurrentPage = capture.page?.verifyUnchanged
        return hash
    }

    private func samePage(as generation: UInt64) async -> Bool {
        guard generation == detector.generationID, !Task.isCancelled, history.canReusePage(at: wallClock()),
              let verifyCurrentPage, await verifyCurrentPage() else { return false }
        return generation == detector.generationID && !Task.isCancelled && history.canReusePage(at: wallClock())
    }

    private func display(_ bundle: SuggestionBundle, for snapshot: FocusedComposerSnapshot, hash: String, local: Bool,
                         reusedFrom epoch: UInt64? = nil) {
        activeOperationTask = nil
        if local {
            detector.invalidate()
            currentGenerationID = detector.generationID
            localSuggestionCount += 1
        }
        failedInput = nil
        if lastErrorMessage != nil { lastErrorMessage = nil }
        markDisplayed(bundle.suggestions.first)
        currentBundle = bundle
        bundleGenerationID = currentGenerationID
        bundleTranscriptFingerprint = hash
        reusedDraftEpoch = epoch
        if selectedSuggestionIndex != 0 { selectedSuggestionIndex = 0 }
        isGhostVisible = snapshot.canSuggestInline && !bundle.suggestions.isEmpty
        if awaitingDebounce { awaitingDebounce = false }
        updateStatus()
    }

    private func rememberInline(_ bundle: SuggestionBundle, for snapshot: FocusedComposerSnapshot,
                                key: CacheKey, onDevice: Bool, ticket: PreparedReplies.Ticket?, rejoined: Bool) {
        failedRefresh = nil
        if onDevice { rememberAlternatives(bundle.suggestions, for: snapshot, fingerprint: key.input) }
        // Keep one owner and one expiry, even when the original request
        // finished without ever leaving the foreground.
        if let ticket {
            prepared.store(bundle, for: ticket)
            rememberTyping(.init(bundle: .init(suggestions: bundle.suggestions), expires: ticket.expires,
                                 draft: nil, epoch: memoryClearEpoch), for: snapshot)
            if rejoined { preparedReplyCount += 1 }
        } else {
            storeCachedBundle(bundle, for: key, snapshot: snapshot)
        }
    }

    private func runOperation(_ mode: SuggestionRequestMode, force: Bool, prompt: String? = nil, quietCheck: Bool = false) async {
        let requireInlineTarget = (mode == .ambientGhost)
        guard !isInserting, let snapshot = activeSnapshot, (!requireInlineTarget || snapshot.canSuggestInline), let app = activeApp else { return }
        guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
            clearMemory()
            return
        }
        var refresh: LocalReply.Refresh?
        if force {
            interruptedReply = nil
            prepared.cancelPending()
            if requireInlineTarget {
                // A second refresh can cancel the first before its page read
                // returns. Keep the original selection and exclusions until
                // a fresh read verifies them or the field is dismissed.
                refresh = LocalReply.Refresh(fingerprint: bundleTranscriptFingerprint, bundle: currentBundle,
                                             index: selectedSuggestionIndex, draft: snapshot.draft)
                    ?? localAlternatives?.refresh
                localAlternatives?.refresh = refresh
                // Revoke before the read. Even a capture failure must not
                // let a rejected reply reappear as a cached draft ending.
                let chat = conversationID(for: snapshot)
                prepared.observe(chat: chat, revision: nil)
                discardSupersededReplies(in: chat, refreshing: true)
            }
            dismissedFingerprint = nil
            invalidate()
            if mode != .steerOrAsk {
                revokeCurrentBundle(keepingRefresh: requireInlineTarget)
            } else {
                isGhostVisible = false
            }
        } else if isBusy {
            return
        }

        if quietCheck { pageCheck = .polling } else { isCapturing = true }
        let op = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeRequest(snapshot: snapshot, app: app, mode: mode, force: force, prompt: prompt, refresh: refresh)
        }
        activeOperationTask = op
        await op.value
        if activeOperationTask == op { activeOperationTask = nil }
    }

    private func executeRequest(
        snapshot: FocusedComposerSnapshot,
        app: SupportedChatApp,
        mode: SuggestionRequestMode,
        force: Bool,
        prompt: String?,
        refresh: LocalReply.Refresh?
    ) async {
        var snapshot = snapshot
        let requireInlineTarget = (mode == .ambientGhost)
        let onDevice = requireInlineTarget && (force ? config.refreshesOnDevice : config.usesLocalModel)
        var generation = detector.generationID
        var dispatchedHash: String?
        var attempt: AutomaticReplyFailures.Key?
        var completed: UnverifiedReply?
        do {
            try Task.checkCancellation()
            // The visible bundle already owns its patch. A successful revision
            // check needs no fingerprints, candidate lookup or status change.
            let checkingBundle = !force && currentBundle != nil && bundleGenerationID == generation
            if checkingBundle, await samePage(as: generation) {
                endCapture()
                if !matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) { clearMemory() }
                return
            }
            try Task.checkCancellation()
            let png = mode != .ambientGhost && config.includesDetailsImage
            let candidatePatch: CGImage?
            if latestComposerPatch != nil || force {
                candidatePatch = nil
            } else if let appearance = emptyAppearance, snapshot.matchesComposer(appearance.snapshot),
               appearance.expires > clock() {
                candidatePatch = appearance.patch
            } else if snapshot.draft != nil, let appearance = draftAppearance,
                      appearance.focus == snapshot.focusToken, appearance.window == snapshot.windowFrameAX,
                      appearance.expires > clock() {
                candidatePatch = appearance.patch
            } else {
                candidatePatch = nil
            }
            let needsImage = png || (latestComposerPatch == nil && candidatePatch == nil && currentBundle == nil && !force &&
                                     (config.conversation.instantSuggestions || config.temporaryLocalReplies ||
                                      interruptedReply != nil || unverifiedReply != nil || !cachedBundles.isEmpty ||
                                      (preparationEnabled && prepared.mayRestore(chat: conversationID(for: snapshot)))))
            let normalizedFingerprint: String
            var screenshot: Data?
            if !force, !checkingBundle, !needsImage, await samePage(as: generation), let verified = history.verifiedText {
                guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                    clearMemory()
                    return
                }
                transcript = verified
                normalizedFingerprint = fingerprint(snapshot)
            } else {
                try Task.checkCancellation()
                let capture = try await (needsImage ? capturer.captureContext(for: snapshot, includePNGData: png)
                                                    : recheckInlineText(for: snapshot, generation: generation))
                guard generation == detector.generationID, !Task.isCancelled else { return }
                guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                    clearMemory()
                    return
                }
                if unverifiedReply != nil, capture.page?.messages.isEmpty ?? capture.transcript.isEmpty {
                    throw AutospeakError.captureUnavailable("Couldn’t verify the latest message.")
                }
                normalizedFingerprint = ingest(capture, for: snapshot)
                // An unfiltered image must not reintroduce outgoing messages
                // that have already been removed from the text transcript.
                if png, history.permitsDetailsImage, let page = capture.page,
                   page.messages.contains(where: { $0.visible && $0.author.isIncoming }),
                   capture.screenshotIsIncomingOnly || page.containsOnlyIncomingMessages {
                    screenshot = capture.screenshotPNGData
                }
            }
            endCapture()
            let pending = unverifiedReply
            unverifiedReply = nil
            if latestComposerPatch == nil, let candidatePatch { latestComposerPatch = candidatePatch }
            if let prior = interruptedReply {
                interruptedReply = nil
                if !force, requireInlineTarget, prior.ticket.expires > clock(),
                   let fresh = ticket(for: snapshot, restoringEditor: true), fresh.matches(prior.ticket),
                   prior.ticket.checkedPage == fresh.checkedPage {
                    // The one-second ticket limits recovery, not subsequent
                    // typing in the editor we have just verified.
                    rememberTyping(.init(bundle: prior.choices, expires: .distantFuture, draft: nil,
                                         epoch: memoryClearEpoch), for: snapshot)
                    display(prior.choices, for: snapshot, hash: normalizedFingerprint, local: true)
                    return
                }
            }
            if !force && (!config.conversation.automaticSuggestions ||
                          (currentBundle != nil && bundleTranscriptFingerprint == normalizedFingerprint) ||
                          waitingForIncoming(snapshot)) {
                if awaitingDebounce { awaitingDebounce = false }
                updateStatus()
                return
            }
            guard !transcript.isEmpty || snapshot.draft != nil, normalizedFingerprint != dismissedFingerprint else {
                if awaitingDebounce { awaitingDebounce = false }
                if force && transcript.isEmpty {
                    lastErrorMessage = contextSummary?.label
                    if onDevice && !config.usesLocalModel && !history.latestIsOutgoing {
                        inlineFailures.requireExplicitRetry(unreadLocalRefresh(snapshot))
                    }
                }
                updateStatus()
                return
            }

            try Task.checkCancellation()
            let now = clock()
            let cacheKey = bundleCacheKey(for: snapshot, transcriptFingerprint: normalizedFingerprint)
            if requireInlineTarget && needsLocalRetry(snapshot, hash: normalizedFingerprint, force: force, now: now) {
                if awaitingDebounce { awaitingDebounce = false }
                updateStatus()
                return
            }
            var ticket: PreparedReplies.Ticket?
            var resumed: Task<SuggestionBundle, Error>?
            var providerDeadline: Date?
            let hash: String
            if force {
                awaitingDebounce = false
                hash = normalizedFingerprint
            } else {
                if let pending, pending.expires > now, pending.focus == snapshot.focusToken,
                   pending.key == cacheKey, pending.page == history.checkedPage,
                   pending.attempt.onDevice == onDevice, !isDetailsOpen {
                    let bundle = SuggestionBundle(suggestions: pending.suggestions)
                    inlineFailures.succeeded(pending.attempt)
                    // The provider interval already started at the original request.
                    if !pending.rejoined {
                        detector.markRequestDispatched(transcriptHash: normalizedFingerprint, now: now, applyCooldown: false)
                    }
                    rememberInline(bundle, for: snapshot, key: cacheKey, onDevice: onDevice,
                                   ticket: pending.ticket, rejoined: pending.rejoined)
                    display(bundle, for: snapshot, hash: normalizedFingerprint, local: false)
                    return
                }
                if let replies = typingReplies(for: snapshot) {
                    let predictions = replies.continuations
                    if !predictions.suggestions.isEmpty {
                        display(predictions, for: snapshot, hash: normalizedFingerprint, local: true,
                                reusedFrom: typingCandidates?.entry.epoch)
                        return
                    }
                }
                if let cached = cachedBundles[cacheKey], cached.expires > now,
                   cached.draft?.focus == (snapshot.draft == nil ? nil : snapshot.focusToken) {
                    rememberTyping(cached, for: snapshot)
                    display(cached.bundle, for: snapshot, hash: normalizedFingerprint, local: true,
                            reusedFrom: cached.draft == nil ? nil : cached.epoch)
                    return
                }
                if let draft = snapshot.draft, let result = earlierEnding(for: snapshot, draft: draft, now: now) {
                    display(result.replies.continuations, for: snapshot, hash: normalizedFingerprint, local: true,
                            reusedFrom: result.epoch)
                    return
                }
                // Someone may have started typing while the host was settling.
                // Reuse only the suffix of a verified matching reply. Never
                // start, join or store a cross-app request containing a draft.
                let lookup: PreparedReplies.Ticket?
                if preparationEnabled, requireInlineTarget, prepared.mayRestore(chat: conversationID(for: snapshot)) {
                    lookup = self.ticket(for: snapshot, readingForDraft: snapshot.draft != nil)
                    if snapshot.draft == nil { ticket = lookup }
                } else {
                    lookup = nil
                }
                if let lookup, let ready = prepared.ready(for: lookup) {
                    let suggestions = snapshot.draft.map { DraftCompletion.continuations(ready.replies, after: $0) } ?? ready.replies
                    if !suggestions.suggestions.isEmpty {
                        rememberTyping(.init(bundle: ready.replies, expires: ready.expires, draft: nil,
                                             epoch: memoryClearEpoch), for: snapshot)
                        preparedReplyCount += 1
                        display(suggestions, for: snapshot, hash: normalizedFingerprint, local: true)
                        return
                    }
                }
                if cacheKey != failedRefresh,
                   let response = InstantSuggestions.suggest(in: history, draft: snapshot.draft, config: config) {
                    let bundle = snapshot.draft.map { DraftCompletion.continuations(response, after: $0) } ?? response
                    storeCachedBundle(bundle, for: cacheKey, snapshot: snapshot)
                    display(bundle, for: snapshot, hash: normalizedFingerprint, local: true)
                    return
                }
                resumed = prepared.rejoin(&ticket)
                guard resumed != nil || now >= automaticRetryDate else { updateStatus(); return }
                let convKey = key(snapshot)
                let screenText = contextSummary?.isScreenText == true && snapshot.draft == nil
                if resumed == nil, !inlineFailures.isEmpty {
                    let input = retryFingerprint(snapshot, exact: normalizedFingerprint)
                    let key = AutomaticReplyFailures.Key(chat: cacheKey.chat, input: input, onDevice: onDevice)
                    if inlineFailures.blocks(key, at: now) {
                        if awaitingDebounce { awaitingDebounce = false }
                        if failedInput != key || lastErrorMessage == nil {
                            if onDevice == config.refreshesOnDevice {
                                lastErrorMessage = "Press ⌥R to retry."
                            } else {
                                lastErrorMessage = onDevice ? "Local replies stopped. Check the model in Settings."
                                    : "Check \(config.provider.title) in Models. Press ⌥R for a local reply."
                            }
                        }
                        failedInput = key
                        updateStatus()
                        return
                    }
                }
                func evaluate() -> ChangeDecision {
                    let schedule = automaticTiming(at: now, fingerprint: normalizedFingerprint)
                    providerDeadline = schedule.providerDeadline
                    var timing = schedule.timing
                    if screenText {
                        // A single OCR substitution shouldn't restart the timer on every read.
                        return detector.evaluateCapture(conversationKey: convKey, rawTranscript: transcript, now: now, config: timing)
                    }
                    if snapshot.isEmpty, snapshot.draft == nil {
                        if onDevice {
                            timing.debounceSeconds = config.conversation.localEmptyDelay
                        } else if config.conversation.instantSuggestions, config.personaStyle != .custom, config.debounceSeconds > 0 {
                            timing.debounceSeconds = config.conversation.emptyEditorDelay
                        }
                    }
                    return detector.evaluateFingerprint(normalizedFingerprint, conversationKey: convKey, now: now, config: timing)
                }
                var decision = resumed == nil ? evaluate() : .trigger(transcriptHash: normalizedFingerprint)
                if case .unchanged = decision, currentBundle == nil {
                    detector.forgetCandidate(conversationKey: convKey, isScreenText: screenText)
                    decision = evaluate()
                }
                switch decision {
                case .trigger(let fingerprint):
                    awaitingDebounce = false
                    hash = fingerprint
                case .waiting:
                    awaitingDebounce = true
                    updateStatus()
                    return
                case .unchanged:
                    awaitingDebounce = false
                    updateStatus()
                    return
                }
            }
            generation = detector.generationID
            currentGenerationID = generation
            dispatchedHash = hash
            if isGhostVisible { isGhostVisible = false }
            if ticket == nil, preparationEnabled, !force, requireInlineTarget, snapshot.draft == nil {
                ticket = self.ticket(for: snapshot)
            }

            let requestedPage = history.checkedPage
            let validThrough = history.validThrough
            let request = SuggestionRequest(
                generationID: generation,
                app: app,
                windowTitle: privacy.redactSensitivePatterns(in: snapshot.windowTitle),
                ocrTranscript: transcript,
                contextCharacterLimit: config.conversation.characterLimit,
                draftPrefix: snapshot.draft,
                mode: mode,
                userSteeringPrompt: prompt.map(privacy.redactSensitivePatterns),
                personaStyle: config.personaStyle,
                voice: config.conversation.matchMyStyle ? history.voice : nil,
                hasSpeakerLabels: contextSummary?.isScreenText == false,
                targetMedia: history.turns.last?.media,
                screenshotPNGData: png ? screenshot : nil
            )
            RuntimeDiagnostics.record("Coordinator", "Generating suggestions")
            isGenerating = true
            status = .generating(app)
            if !onDevice, requireInlineTarget, config.temporaryLocalReplies,
               force || unavailablePreviewHash != normalizedFingerprint {
                if resumed != nil, let ticket, !isDetailsOpen, !waitingForIncoming(snapshot),
                   let preview = prepared.takePreview(for: ticket) {
                    showTemporaryReply(preview, fingerprint: normalizedFingerprint, generation: generation)
                } else if force, let alternatives = localAlternatives, !alternatives.choices.isEmpty,
                          alternatives.focus == snapshot.focusToken,
                          alternatives.key == cacheKey, alternatives.page == history.checkedPage,
                          alternatives.expires > now, let end = history.validThrough, end > wallClock(),
                          latestComposerPatch != nil, !isDetailsOpen, !waitingForIncoming(snapshot) {
                    // Forced reads checked the exact editor and page above.
                    // Keep the original expiry and issue fresh display tokens.
                    showTemporaryReply(alternatives.choices, fingerprint: normalizedFingerprint, generation: generation)
                } else {
                    startLocalPreview(request, snapshot: snapshot, fingerprint: normalizedFingerprint, refresh: refresh)
                }
            }
            if let providerDeadline {
                guard previewTask != nil else { resumePolling(); return }
                guard let verified = try await revalidateDelayedRequest(snapshot, generation: generation,
                    fingerprint: normalizedFingerprint, deadline: providerDeadline) else { return }
                snapshot = verified
                ticket = self.ticket(for: snapshot)
            }
            let startedAt = clock()
            if requireInlineTarget {
                attempt = .init(chat: cacheKey.chat, input: force ? retryFingerprint(snapshot, exact: hash) : hash,
                                onDevice: onDevice)
            }
            let provider: any SuggestionBackend
            if onDevice {
                // Never fall back to a network request when local inference fails.
                guard let localBackend else { throw LocalModelFailure.unavailable }
                if resumed == nil { localModelRequestCount += 1 }
                provider = localBackend
            } else {
                if resumed == nil {
                    detector.markRequestStarted(now: startedAt)
                    requestCount += 1
                }
                provider = backend
            }
            let generated: SuggestionBundle
            if let resumed {
                do {
                    generated = try await resumed.value
                } catch is CancellationError {
                    // A prepared job can age out while the user is back in
                    // the chat. Its expiry isn't a provider outage.
                    guard generation == detector.generationID, !Task.isCancelled else { return }
                    resumePolling()
                    return
                }
            } else if let ticket {
                generated = try await prepared.start(ticket, provider: provider, request: request,
                    onAwayFailure: { [weak self, attempt] error in
                        if let attempt { self?.recordAwayFailure(error, for: attempt) }
                    }).value
            } else {
                prepared.cancelPending()
                generated = try await provider.generateSuggestions(for: request)
            }
            try Task.checkCancellation()
            guard generation == detector.generationID else { return }
            stopLocalPreview()
            let response = refresh?.order(generated, fingerprint: normalizedFingerprint) ?? generated
            let bundle = snapshot.draft.map { DraftCompletion.continuations(response, after: $0) } ?? response
            guard generation == detector.generationID, !Task.isCancelled else { return }
            if requireInlineTarget, let focused = activeSnapshot, focused.focusesPreview(snapshot) {
                snapshot = focused
            }
            guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                clearMemory()
                return
            }
            // A model request can outlive the message it answers. Use the same
            // row and content check as Tab when the field already has a patch.
            if !force, let attempt, let requestedPage, let validThrough, !bundle.suggestions.isEmpty,
               !underMemoryPressure, !isDetailsOpen, !waitingForIncoming(snapshot) {
                let lifetime = min(30, validThrough.timeIntervalSince(wallClock()))
                let expires = min(clock().addingTimeInterval(lifetime), ticket?.expires ?? .distantFuture)
                completed = UnverifiedReply(key: cacheKey, focus: snapshot.focusToken, page: requestedPage,
                                            expires: expires, attempt: attempt, suggestions: bundle.suggestions,
                                            ticket: ticket, rejoined: resumed != nil)
            }
            isCapturing = true
            var fresh: CapturedWindowContext?
            let finishing = requireInlineTarget ? normalizedFingerprint : nil
            do {
                if latestComposerPatch == nil {
                    fresh = try await recheckInlineText(for: snapshot, generation: generation,
                                                        finishing: finishing, needsPatch: true)
                } else if await samePage(as: generation) {
                    fresh = nil
                } else {
                    guard generation == detector.generationID, !Task.isCancelled else { return }
                    if requireInlineTarget, let focused = activeSnapshot, focused.focusesPreview(snapshot) {
                        snapshot = focused
                    }
                    guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                        clearMemory()
                        return
                    }
                    fresh = try await recheckInlineText(for: snapshot, generation: generation, finishing: finishing)
                }
            } catch AutospeakError.captureUnavailable where requireInlineTarget && activeSnapshot?.focusesPreview(snapshot) == true {
                // Gaining focus can detach the old message list during the read.
                fresh = nil
            }
            guard generation == detector.generationID, !Task.isCancelled else { return }
            var changedBeforeFocus = false
            if requireInlineTarget, let focused = activeSnapshot, focused.focusesPreview(snapshot) {
                // An unfocused read (even a successful revision check) cannot
                // authorize Tab. Keep the model result and verify the new field.
                guard matchesLiveFocus(focused, requireInlineTarget: true) else {
                    clearMemory()
                    return
                }
                changedBeforeFocus = recordBeforeFocus(fresh, for: snapshot, fingerprint: normalizedFingerprint)
                snapshot = focused
                fresh = try await recheckInlineText(for: snapshot, generation: generation,
                                                    finishing: finishing, needsPatch: latestComposerPatch == nil)
            }
            guard generation == detector.generationID, !Task.isCancelled else { return }
            guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                clearMemory()
                return
            }
            if requireInlineTarget, !transcript.isEmpty, let fresh,
               fresh.page?.messages.isEmpty ?? fresh.transcript.isEmpty {
                throw AutospeakError.captureUnavailable("Couldn’t verify the latest message.")
            }
            endCapture()
            activeOperationTask = nil
            isGenerating = false
            lastErrorMessage = nil
            failedInput = nil
            if onDevice {
                retryLocalAt = .distantPast
            } else {
                consecutiveFailures = 0
                retryBackendAt = .distantPast
            }
            let currentFingerprint = fresh.map { ingest($0, for: snapshot) } ?? fingerprint(snapshot)
            if resumed != nil, let ticket, ticket.expires <= clock() {
                resumePolling()
                return
            }
            guard !changedBeforeFocus, currentFingerprint == normalizedFingerprint else {
                RuntimeDiagnostics.record("Coordinator", "Conversation changed during generation")
                revokeCurrentBundle()
                detector.restartDebounce()
                awaitingDebounce = true
                if isDetailsOpen { lastErrorMessage = "Conversation changed. Refresh to see new replies." }
                updateStatus()
                return
            }
            if let dispatchedHash, resumed == nil {
                // The model's runtime already counts toward the minimum interval.
                detector.markRequestDispatched(transcriptHash: dispatchedHash, now: startedAt, applyCooldown: !onDevice)
            }
            if let attempt, force, onDevice, !config.usesLocalModel, bundle.suggestions.isEmpty {
                inlineFailures.requireExplicitRetry(attempt)
                failedInput = attempt
                lastErrorMessage = "No local reply. Press ⌥R to try again."
                updateStatus()
                return
            }
            if let attempt { inlineFailures.succeeded(attempt) }
            if showingTemporaryReply && bundle.suggestions.isEmpty {
                // A model can return full sentences that don't extend the draft.
                // Keep the valid completion in that case.
                showingTemporaryReply = false
                updateStatus()
                return
            }
            showingTemporaryReply = false
            if mode == .ambientGhost {
                rememberInline(bundle, for: snapshot, key: cacheKey, onDevice: onDevice,
                               ticket: ticket, rejoined: resumed != nil)
            }
            RuntimeDiagnostics.record("Coordinator", "Suggestions received")
            display(bundle, for: snapshot, hash: normalizedFingerprint, local: false)
        } catch {
            guard generation == detector.generationID, !Task.isCancelled else { return }
            if isCapturing || pageCheck == .polling, case AutospeakError.privacyBlocked = error {
                clearMemory()
                return
            }
            if force && requireInlineTarget {
                failedRefresh = bundleCacheKey(for: snapshot, transcriptFingerprint: fingerprint(snapshot))
            }
            stopLocalPreview()
            showingTemporaryReply = false
            // A failed provider cannot vouch for a local reply. Leave any
            // concurrent focus check in charge of enabling Tab on that reply.
            let wasCapturing = isCapturing || pageCheck == .polling
            if wasCapturing { endCapture() }
            activeOperationTask = nil
            isGenerating = false
            // Revoke stale replies on capture failure so old ghosts cannot re-activate after isCapturing clears.
            if wasCapturing {
                verifyCurrentPage = nil
                emptyAppearance = nil
                draftAppearance = nil
                revokeCurrentBundle()
                if case AutospeakError.captureUnavailable = error {
                    if let completed, completed.expires > clock(), completed.page == history.checkedPage,
                       !underMemoryPressure, !isDetailsOpen, snapshot.matchesComposer(activeSnapshot) {
                        unverifiedReply = completed
                        latestComposerPatch = nil
                    }
                } else {
                    unverifiedReply = nil
                }
                if attempt == nil && unverifiedReply == nil {
                    nextAllowedCaptureAt = clock().addingTimeInterval(config.minimumRequestIntervalSeconds)
                }
            }
            // The provider already ran when the final read fails. Delay that
            // input alone so a new message can use the normal provider interval.
            if !wasCapturing { delayRetry(onDevice: onDevice) }
            if force && onDevice && !config.usesLocalModel {
                let input = attempt ?? (transcript.isEmpty ? unreadLocalRefresh(snapshot)
                    : .init(chat: conversationID(for: snapshot),
                            input: retryFingerprint(snapshot, exact: fingerprint(snapshot)), onDevice: true))
                inlineFailures.requireExplicitRetry(input)
                failedInput = input
            } else if let attempt, !(error is CancellationError) {
                inlineFailures.failed(attempt, error: error, retryAt: wasCapturing ? clock().addingTimeInterval(5) : .distantPast)
                failedInput = attempt
            }
            if !onDevice, unverifiedReply == nil, !wasCapturing || attempt == nil {
                detector.markRequestFailed(now: clock())
            }
            if unverifiedReply != nil {
                RuntimeDiagnostics.record("Coordinator", "Waiting for the same chat before showing the reply")
            } else if wasCapturing {
                RuntimeDiagnostics.record("Coordinator", "Capture failed. Refocus the chat and check Screen Recording.", issue: true)
            } else if onDevice {
                RuntimeDiagnostics.record("Coordinator", "On-device reply failed. Check the model in Settings.", issue: true)
            } else {
                RuntimeDiagnostics.record("Coordinator", "Suggestion request failed. Check the provider in Models.", issue: true)
            }
            let message = (error as? URLError)?.code == .notConnectedToInternet
                ? "No internet connection. Reconnect and refresh." : error.localizedDescription
            lastErrorMessage = message
            status = .error(message)
        }
    }

    /// A sent row can disappear when focus rebuilds the list. Retain that
    /// evidence, but never reuse the old field's verifier for the focused one.
    private func recordBeforeFocus(_ read: CapturedWindowContext?, for field: FocusedComposerSnapshot,
                                   fingerprint hash: String) -> Bool {
        guard let read, read.page?.messages.isEmpty == false else { return false }
        let changed = ingest(read, for: field) != hash
        verifyCurrentPage = nil
        return changed
    }

    /// Tab, Escape, an edit or a chat switch can cancel the wait without
    /// starting a CLI. Never dispatch from a transcript captured before it.
    private func revalidateDelayedRequest(_ snapshot: FocusedComposerSnapshot, generation: UInt64,
                                          fingerprint hash: String, deadline: Date) async throws -> FocusedComposerSnapshot? {
        waitingForProvider = true
        let remaining = deadline.timeIntervalSince(clock())
        if remaining > 0 { try await waitForProviderSlot(.seconds(remaining)) }
        guard generation == currentGenerationID, !Task.isCancelled else { return nil }
        waitingForProvider = false
        guard var field = activeSnapshot, field.matchesComposer(snapshot) || field.focusesPreview(snapshot),
              matchesLiveFocus(field, requireInlineTarget: true) else { clearMemory(); return nil }
        pageCheck = .polling
        var changedBeforeFocus = false
        while true {
            let fresh: CapturedWindowContext?
            do {
                fresh = try await recheckInlineText(for: field, generation: generation)
            } catch AutospeakError.captureUnavailable where activeSnapshot?.focusesPreview(field) == true {
                fresh = nil
            } catch AutospeakError.privacyBlocked {
                if generation == currentGenerationID, !Task.isCancelled { clearMemory() }
                return nil
            }
            guard generation == currentGenerationID, !Task.isCancelled else { return nil }
            guard let current = activeSnapshot, current.matchesComposer(field) || current.focusesPreview(field),
                  matchesLiveFocus(current, requireInlineTarget: true) else {
                clearMemory()
                return nil
            }
            // Only the unfocused-to-focused transition can repeat this read.
            // Keep Tab disarmed until the focused list has been checked.
            if current.focusesPreview(field) {
                changedBeforeFocus = recordBeforeFocus(fresh, for: field, fingerprint: hash)
                field = current
                continue
            }
            guard clock() >= deadline, let fresh, fresh.page != nil, ingest(fresh, for: current) == hash,
                  !changedBeforeFocus, !waitingForIncoming(current) else {
                detector.restartDebounce()
                resumePolling()
                return nil
            }
            endCapture()
            return current
        }
    }

    /// Without a usable preview, resume ordinary page polling until the
    /// provider is due. An unannounced incoming message can then be detected.
    private func resumePolling() {
        revokeCurrentBundle()
        invalidate()
        awaitingDebounce = true
    }

    private func stopLocalPreview() {
        waitingForProvider = false
        previewTask?.cancel()
        previewTask = nil
    }

    /// Once a person accepts, cycles or expands a local reply, an arriving
    /// CLI response must not switch the text under their fingers.
    private func keepTemporaryReply(check: PageCheck = .idle) {
        guard showingTemporaryReply else { return }
        stopLocalPreview()
        prepared.interruptForeground()
        activeOperationTask?.cancel()
        activeOperationTask = nil
        pageCheck = check
        if isCapturing { isCapturing = false }
        isGenerating = false
        showingTemporaryReply = false
        updateStatus()
    }

    /// The CLI owns the operation and the cache. A foreground-only preview
    /// can display sooner, but never changes the request or its generation.
    private func startLocalPreview(_ request: SuggestionRequest, snapshot: FocusedComposerSnapshot,
                                   fingerprint hash: String, refresh: LocalReply.Refresh?) {
        guard let localBackend, !isDetailsOpen, snapshot.canSuggestInline, !waitingForIncoming(snapshot),
              clock() >= retryLocalAt, canStartOptionalLocalWork else { return }
        stopLocalPreview()
        let generation = currentGenerationID
        previewTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.currentGenerationID == generation,
                  self.isGenerating, !self.isCapturing else { return }
            defer {
                if !Task.isCancelled, self.currentGenerationID == generation,
                   self.waitingForProvider, !self.showingTemporaryReply {
                    self.resumePolling()
                }
            }
            guard !self.underMemoryPressure else { return }
            self.localModelRequestCount += 1
            let result: SuggestionBundle
            do {
                var preview = request
                preview.isLocalPreview = true
                let generated = try await localBackend.generateSuggestions(for: preview)
                result = refresh?.order(generated, fingerprint: hash) ?? generated
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled && self.currentGenerationID == generation {
                    self.retryLocalAt = self.clock().addingTimeInterval(5)
                    if self.waitingForProvider { self.unavailablePreviewHash = hash }
                }
                return
            }
            let bundle = snapshot.draft.map { DraftCompletion.continuations(result, after: $0) } ?? result
            guard !Task.isCancelled, self.currentGenerationID == generation else { return }
            guard !bundle.suggestions.isEmpty else {
                if self.waitingForProvider { self.unavailablePreviewHash = hash }
                return
            }
            guard self.isGenerating, !self.isCapturing, let field = self.activeSnapshot,
                  field.matchesComposer(snapshot) || field.focusesPreview(snapshot),
                  self.matchesLiveFocus(field, requireInlineTarget: true) else { return }
            let fresh: CapturedWindowContext?
            do {
                if self.latestComposerPatch == nil {
                    fresh = try await self.capturer.captureContext(for: field, includePNGData: false)
                } else if await self.samePage(as: generation) {
                    fresh = nil
                } else {
                    try Task.checkCancellation()
                    fresh = try await self.capturer.recheckText(for: field)
                }
            } catch {
                if case AutospeakError.privacyBlocked = error, self.currentGenerationID == generation,
                   !Task.isCancelled { self.clearMemory() }
                return
            }
            guard !Task.isCancelled, self.currentGenerationID == generation, self.isGenerating,
                  !self.isCapturing, self.activeSnapshot == field,
                  self.matchesLiveFocus(field, requireInlineTarget: true) else { return }
            let revision = fresh.map { self.ingest($0, for: field) } ?? self.fingerprint(field)
            guard revision == hash, !self.waitingForIncoming(field) else {
                self.invalidate()
                self.revokeCurrentBundle()
                self.detector.restartDebounce()
                return
            }
            self.previewTask = nil
            self.rememberAlternatives(bundle.suggestions, for: field, fingerprint: hash)
            self.showTemporaryReply(bundle.suggestions, fingerprint: hash, generation: generation)
        }
    }

    private func showTemporaryReply(_ choices: [ReplySuggestion], fingerprint: String, generation: UInt64) {
        markDisplayed(choices.first)
        currentBundle = SuggestionBundle(suggestions: choices)
        reusedDraftEpoch = nil
        bundleTranscriptFingerprint = fingerprint
        bundleGenerationID = generation
        if selectedSuggestionIndex != 0 { selectedSuggestionIndex = 0 }
        showingTemporaryReply = true
        isGhostVisible = true
        updateStatus()
    }

    private func updateStatus() {
        let next: AutospeakStatus
        if activeApp != nil, failedInput != nil, let message = lastErrorMessage, !isGenerating, !isDetailsOpen {
            next = .error(message)
        } else if let app = activeApp {
            next = activeGhostText != nil
                ? .showingGhost(app: app, suggestionIndex: selectedSuggestionIndex, total: currentBundle?.suggestions.count ?? 0)
                : .watching(app)
        } else {
            next = config.isEnabled ? .idle : .paused
        }
        if next != status { status = next }
    }

    // Menu items also need to identify the closed state they were built for.
    // Request generations change during a refresh, even while the panel stays open.
    public struct DetailsSession: Hashable, Sendable {
        fileprivate let focus: UUID?
        fileprivate let epoch: UInt64
        fileprivate let revision: UInt64
        public let isOpen: Bool
    }

    private var detailsRevision: UInt64 = 0
    public var detailsSession: DetailsSession {
        DetailsSession(focus: activeSnapshot?.focusToken, epoch: memoryClearEpoch,
                       revision: detailsRevision, isOpen: isDetailsOpen)
    }

    public func closeDetails(in session: DetailsSession) {
        guard isDetailsOpen, session == detailsSession else { return }
        insertingGeneration = nil
        isDetailsOpen = false
        previewedTruncatedSuggestion = nil
        pendingManualCopyReply = nil
        invalidate()
        revokeCurrentBundle()
        updateStatus()
    }

    public func refreshDetails(in session: DetailsSession? = nil) async {
        guard isDetailsOpen, session == nil || session == detailsSession else { return }
        previewedTruncatedSuggestion = nil
        pendingManualCopyReply = nil
        await runOperation(.moreDetails, force: true)
    }

    public func submitSteeringPrompt(_ prompt: String, in session: DetailsSession? = nil) async {
        guard isDetailsOpen, session == nil || session == detailsSession,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        previewedTruncatedSuggestion = nil
        pendingManualCopyReply = nil
        await runOperation(.steerOrAsk, force: true, prompt: prompt)
    }

    @discardableResult
    public func acceptDisplayedSuggestion(_ token: DisplayedSuggestionToken, via edit: (any TextInserting)? = nil,
                                          in session: DetailsSession? = nil) async -> Bool {
        if let session, !isDetailsOpen || session != detailsSession { return false }
        return await acceptDisplayedSuggestion(token, via: edit, pageVerified: false)
    }

    private func acceptDisplayedSuggestion(_ token: DisplayedSuggestionToken, via edit: (any TextInserting)?,
                                           pageVerified: Bool) async -> Bool {
        guard !Task.isCancelled, canUseDisplayedReplies,
              token.generationID == currentGenerationID,
              token.generationID == bundleGenerationID,
              let snapshot = activeSnapshot,
              snapshot.hasKeyboardFocus,
              snapshot.canSuggestInline,
              snapshot.focusToken == token.focusToken,
              matchesLiveFocus(snapshot, requireInlineTarget: true)
        else { return false }

        let matchesBundle = currentBundle?.suggestions.contains(where: { $0.id == token.suggestionID && $0.text == token.text }) == true
        let matchesPreview = previewedTruncatedSuggestion.map { $0.id == token.suggestionID && $0.text == token.text } == true
        guard matchesBundle || matchesPreview else { return false }
        keepTemporaryReply()
        insertingGeneration = token.generationID
        defer {
            if insertingGeneration == token.generationID { insertingGeneration = nil }
        }
        if pageVerified { return await insert(token.text, into: snapshot, via: edit ?? inserter) }
        if await samePage(as: token.generationID) {
            guard matchesLiveFocus(snapshot, requireInlineTarget: true) else { return false }
            return await insert(token.text, into: snapshot, via: edit ?? inserter)
        }
        guard token.generationID == currentGenerationID, !Task.isCancelled else { return false }
        do {
            let fresh = try await capturer.recheckText(for: snapshot)
            guard !Task.isCancelled, token.generationID == currentGenerationID,
                  matchesLiveFocus(snapshot, requireInlineTarget: true) else { return false }
            let original = bundleTranscriptFingerprint
            guard ingest(fresh, for: snapshot) == original else {
                lastErrorMessage = "Conversation changed. Refresh to see new replies."
                updateStatus()
                return false
            }
        } catch {
            if !Task.isCancelled, token.generationID == currentGenerationID {
                if case AutospeakError.privacyBlocked = error {
                    clearMemory()
                    return false
                }
                revokeCurrentBundle()
                lastErrorMessage = "Couldn’t verify the latest message. Refresh to try again."
                updateStatus()
            }
            return false
        }
        return await insert(token.text, into: snapshot, via: edit ?? inserter)
    }

    public func acceptSuggestion(at index: Int) async {
        guard let token = displayedToken(forSuggestionAt: index) else { return }
        _ = await acceptDisplayedSuggestion(token)
    }

    /// Clicking in the panel can't supply a key event. Put the selected row back
    /// into the composer for a normal, fully verified Tab acceptance.
    public func previewInline(_ token: DisplayedSuggestionToken, at index: Int) {
        guard isDetailsOpen, usesEditorInput, displayedToken(forSuggestionAt: index) == token,
              let snapshot = activeSnapshot, matchesLiveFocus(snapshot, requireInlineTarget: true)
        else { return }
        selectedSuggestionIndex = index
        pendingManualCopyReply = nil
        previewedTruncatedSuggestion = nil
        lastErrorMessage = nil
        isDetailsOpen = false
        isGhostVisible = true
        updateStatus()
    }

    @discardableResult
    private func insert(_ text: String, into snapshot: FocusedComposerSnapshot, via edit: any TextInserting) async -> Bool {
        guard !Task.isCancelled, snapshot.canSuggestInline,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // Preserve the exact displayed text if this editor does not confirm the edit.
        isGhostVisible = false
        let generation = currentGenerationID
        let result = await edit.insertAndCheck(text, into: snapshot)
        guard insertingGeneration == generation, !Task.isCancelled else { return result == .verified }
        if result == .editorChanged, let app = activeApp {
            guard let current = activeSnapshot, current.matchesFocusTarget(snapshot, allowInputReflow: true) else { return false }
            if let focusRevalidator {
                guard let live = focusRevalidator(), !live.isEmpty,
                      case .allow(let currentApp) = privacy.evaluate(snapshot: live, config: config), currentApp == app,
                      live.matchesFocusTarget(snapshot, allowInputReflow: true) else { return false }
                // Readback can beat the editor's value-change notification.
                // Bind recovery to the edited field so that notification doesn't clear it.
                if !live.matchesComposer(current) { await handleFocusUpdate(live) }
                guard insertingGeneration == generation, !Task.isCancelled else { return false }
            }
            // Do not cover a populated composer or encourage a duplicate paste.
            dismiss()
            pendingManualCopyReply = text
            return false
        }
        let ok = result == .verified
        // Sending or deleting the inserted text can leave the same empty
        // editor behind before readback completes. Respect that dismissal.
        guard generation == currentGenerationID, !Task.isCancelled,
              activeSnapshot?.focusToken == snapshot.focusToken,
              matchesLiveFocus(snapshot, requireInlineTarget: !ok)
        else { return ok }
        if ok {
            dismiss()
            return true
        }
        pendingManualCopyReply = text
        isDetailsOpen = true
        lastErrorMessage = "Couldn’t confirm the edit. Check the textbox before pasting."
        status = .error("Check the draft or copy the suggestion in More Details")
        return false
    }

    public func clearPendingManualCopy() {
        if pendingManualCopyReply != nil { lastErrorMessage = nil }
        pendingManualCopyReply = nil
        updateStatus()
    }

    public func keyAction(for event: KeyboardStateMachine.KeyEvent, isGhostTruncated: Bool = false) -> KeyboardStateMachine.KeyAction {
        keyAction(for: event, isGhostTruncated: isGhostTruncated, canUseDisplayedReplies: canUseDisplayedReplies)
    }

    private func keyAction(for event: KeyboardStateMachine.KeyEvent, isGhostTruncated: Bool,
                           canUseDisplayedReplies: Bool) -> KeyboardStateMachine.KeyAction {
        // Page checks suppress acceptance tokens, but Escape must still apply
        // to the reply the user sees, including one currently being replaced.
        if event == .escape, activeApp != nil, !isInserting,
           isGhostVisible || isGenerating || awaitingDebounce {
            return .dismissGhostAndPassThrough
        }
        var machine = KeyboardStateMachine()
        machine.isAllowedContext = activeApp != nil
        machine.canInsertInline = activeSnapshot?.canSuggestInline == true && activeSnapshot?.hasKeyboardFocus == true
        machine.isGhostVisible = isGhostVisible && canUseDisplayedReplies && config.maxGhostTextCharacters > 0 &&
            bundleGenerationID == currentGenerationID
        machine.isDetailsOpen = isDetailsOpen
        machine.selectedSuggestionIndex = selectedSuggestionIndex
        machine.suggestions = (bundleGenerationID == currentGenerationID && canUseDisplayedReplies) ? (currentBundle?.suggestions.map(\.text) ?? []) : []
        if machine.isGhostVisible, event == .tab(modifiers: []), machine.suggestions.indices.contains(selectedSuggestionIndex) {
            machine.isGhostTruncated = isGhostTruncated ||
                machine.suggestions[selectedSuggestionIndex].count > config.maxGhostTextCharacters
        }
        return machine.handle(event)
    }

    /// Verify the exact reply before freezing it, including when the event tap
    /// still holds its token while another read has disabled new tokens.
    private func verifyDisplayedTab(_ event: KeyboardStateMachine.KeyEvent, token: DisplayedSuggestionToken,
                                    truncated: Bool) async -> Bool {
        let index: Int
        switch keyAction(for: event, isGhostTruncated: truncated, canUseDisplayedReplies: true) {
        case .consumeAndAcceptSuggestion(let target, _), .consumeAndPreviewTruncated(let target, _),
             .consumeAndCycleSuggestion(let target, _): index = target
        default: return false
        }
        guard bundleToken(at: index) == token, let snapshot = activeSnapshot,
              matchesLiveFocus(snapshot, requireInlineTarget: true), !Task.isCancelled else { return false }
        // Cancel the replacement, but keep Tab disarmed until our own check
        // finishes. A late notification must not complete this check for us.
        keepTemporaryReply(check: .tab)
        pageCheck = .tab
        let verified = await verifyPendingReply(snapshot, generation: token.generationID, check: .tab)
        guard token.generationID == currentGenerationID, pageCheck == .tab else { return false }
        pageCheck = .idle
        guard verified, !Task.isCancelled, bundleToken(at: index) == token, !waitingForIncoming(snapshot) else {
            revokeCurrentBundle()
            updateStatus()
            return false
        }
        updateStatus()
        return true
    }

    @discardableResult
    public func handleKeyEvent(
        _ event: KeyboardStateMachine.KeyEvent,
        expectedToken: DisplayedSuggestionToken? = nil,
        expectedDetailsSession: DetailsSession? = nil,
        isGhostTruncated: Bool = false,
        sendOrigin: SendOrigin? = nil,
        via edit: (any TextInserting)? = nil
    ) async -> KeyboardStateMachine.KeyAction {
        if let session = expectedDetailsSession, session != detailsSession {
            // The host can report the next edit before a passed-through Escape
            // arrives. Retire only endings available at key-down, including
            // one already restored by that edit. Leave newer work alone.
            if event == .escape, !session.isOpen, !isDetailsOpen, session.revision == detailsRevision,
               let focus = session.focus, focus == activeSnapshot?.focusToken {
                clearDraftReplies(through: session.epoch)
                if let reusedDraftEpoch, reusedDraftEpoch <= session.epoch {
                    revokeCurrentBundle()
                    updateStatus()
                }
            }
            return .passThrough
        }
        if let sendOrigin, sendOrigin.focus != activeSnapshot?.focusToken ||
            (sendOrigin.incoming != nil && sendOrigin.incoming != history.incomingID) { return .passThrough }
        if event == .escape { clearDraftReplies() }
        if event == .returnOrEnter, let field = activeSnapshot, field.hasKeyboardFocus, !field.isEmpty || sendOrigin != nil {
            let confirmed = field.isEmpty && history.incomingID != nil
            let confirmBy = confirmed ? nil : clock().addingTimeInterval(3)
            if confirmed, let incoming = history.incomingID {
                confirmAnswer(incoming, chat: conversationID(for: field))
            } else if preparationEnabled {
                let chat = conversationID(for: field)
                if let incoming = history.incomingID {
                    // An immediate app switch can precede the sent bubble.
                    // Preserve only the normal three-second confirmation window.
                    prepared.markAnswered(chat: chat, incoming: incoming, confirmBy: confirmBy)
                } else {
                    prepared.observe(chat: chat, revision: nil)
                }
            }
            pendingSend = confirmBy.map { (history.incomingID, $0) }
            clearDraftReplies()
        }
        var verifiedTab = false
        if case .tab = event, let expectedToken {
            if isCheckingPage && isGhostVisible {
                if showingTemporaryReply {
                    guard await verifyDisplayedTab(event, token: expectedToken, truncated: isGhostTruncated)
                    else { return .passThrough }
                    verifiedTab = true
                } else {
                    await activeOperationTask?.value
                }
            }
            guard !Task.isCancelled, isGhostVisible, currentDisplayedTokens.contains(expectedToken) else { return .passThrough }
        }
        let action = keyAction(for: event, isGhostTruncated: isGhostTruncated)
        switch action {
        case .consumeAndPreviewTruncated(let index, _), .consumeAndCycleSuggestion(let index, _):
            // These choices freeze the reply without going through insertion's
            // page check. Verify even if no poll or notification has started.
            if !verifiedTab {
                guard let token = displayedToken(forSuggestionAt: index),
                      expectedToken == nil || expectedToken == token,
                      await verifyDisplayedTab(event, token: token, truncated: isGhostTruncated)
                else { return .passThrough }
            }
        default: break
        }
        switch action {
        case .consumeAndAcceptSuggestion(let index, let text):
            if let expectedToken {
                guard expectedToken.text == text, displayedToken(forSuggestionAt: index) == expectedToken else { return .passThrough }
                _ = await acceptDisplayedSuggestion(expectedToken, via: edit, pageVerified: verifiedTab)
            } else if let token = displayedToken(forSuggestionAt: index), token.text == text {
                _ = await acceptDisplayedSuggestion(token, via: edit)
            }
        case .consumeAndPreviewTruncated(let index, let text):
            guard let snapshot = activeSnapshot, matchesLiveFocus(snapshot, requireInlineTarget: true)
            else { return .passThrough }
            if let expectedToken {
                guard displayedToken(forSuggestionAt: index) == expectedToken, expectedToken.text == text
                else { return .passThrough }
            }
            keepTemporaryReply()
            if let bundle = currentBundle, bundle.suggestions.indices.contains(index), bundle.suggestions[index].text == text {
                previewedTruncatedSuggestion = bundle.suggestions[index]
                if index >= KeyboardStateMachine.numberedReplyLimit {
                    // Option-Tab can reach more suggestions than the panel has
                    // number keys. Give the preview a key without losing a reply.
                    var choices = bundle.suggestions
                    choices.insert(choices.remove(at: index), at: 0)
                    currentBundle = .init(suggestions: choices, topicSummary: bundle.topicSummary,
                                          terms: bundle.terms, answerToUserQuestion: bundle.answerToUserQuestion)
                    selectedSuggestionIndex = 0
                }
            } else {
                previewedTruncatedSuggestion = ReplySuggestion(text: text, tone: "preview")
            }
            isGhostVisible = false
            isDetailsOpen = true
            updateStatus()
        case .consumeAndCycleSuggestion(let index, _):
            guard let snapshot = activeSnapshot, matchesLiveFocus(snapshot, requireInlineTarget: true)
            else { return .passThrough }
            if let expectedToken, displayedToken(forSuggestionAt: index) != expectedToken { return .passThrough }
            keepTemporaryReply()
            selectedSuggestionIndex = index
            if let choices = currentBundle?.suggestions, choices.indices.contains(index) {
                markDisplayed(choices[index])
            }
            updateStatus()
        case .consumeAndToggleDetails:
            if isDetailsOpen {
                closeDetails(in: detailsSession)
            } else {
                isDetailsOpen = true
                await refreshDetails()
            }
        case .consumeAndRefresh:
            // A truncated reply can open Details without contacting the selected provider.
            // Keep the user's choice for Option-R even while that panel is open.
            if isDetailsOpen && !config.refreshesOnDevice {
                await refreshDetails()
            } else {
                guard activeSnapshot?.canSuggestInline == true else { return .passThrough }
                if isDetailsOpen { isDetailsOpen = false }
                pendingManualCopyReply = nil
                await runOperation(.ambientGhost, force: true)
            }
        case .dismissGhostAndPassThrough:
            if event == .escape {
                if let field = activeSnapshot {
                    prepared.observe(chat: conversationID(for: field), revision: nil)
                    dismissedFingerprint = bundleTranscriptFingerprint ?? fingerprint(field)
                }
            }
            dismiss()
        case .passThrough:
            switch event {
            case .escape, .returnOrEnter, .otherPrintableOrEditingKey, .mouseClick, .scrollOrWindowMoved:
                if event == .escape, let reply = unverifiedReply { dismissedFingerprint = reply.key.input }
                if isBusy || awaitingReplyVerification { dismiss() }
            default: break
            }
        }
        return action
    }
}
