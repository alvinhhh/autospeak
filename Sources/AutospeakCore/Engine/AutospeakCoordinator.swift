import Combine
import CoreGraphics
import Foundation

@MainActor public final class AutospeakCoordinator: ObservableObject {
    @Published public var config: AutospeakConfig {
        didSet {
            if oldValue != config {
                consecutiveFailures = 0
                retryBackendAt = .distantPast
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
    @Published public private(set) var isDetailsOpen = false
    @Published public private(set) var isCapturing = false
    @Published public private(set) var isGenerating = false
    @Published public private(set) var awaitingDebounce = false
    @Published public private(set) var contextSummary: ContextSummary?
    @Published public private(set) var requestCount = 0
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var latestComposerPatch: CGImage?
    @Published public private(set) var currentGenerationID: UInt64 = 0
    @Published public private(set) var bundleGenerationID: UInt64 = 0
    @Published public private(set) var memoryClearEpoch: UInt64 = 0
    /// Preserves the exact truncated reply the user pressed Tab on so Details displays it cleanly.
    @Published public private(set) var previewedTruncatedSuggestion: ReplySuggestion?
    /// Preserves a reply whose element-bound AX insertion was unsupported by the app so the user can Copy it from Details.
    @Published public private(set) var pendingManualCopyReply: String?

    /// Optional live focus revalidator checked before capture, after capture, and before display/insertion.
    public var focusRevalidator: (@MainActor () -> FocusedComposerSnapshot?)?

    public var isBusy: Bool { isCapturing || isGenerating || isInserting }

    /// These rich text editors need the user's accepting key to deliver an input event.
    public var usesEditorInput: Bool {
        (activeApp == .instagram || activeApp == .discord) && activeSnapshot?.axRole == "AXTextArea"
    }

    public var activeGhostText: String? {
        guard isGhostVisible, !isBusy,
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
        guard !isBusy,
              bundleGenerationID == currentGenerationID,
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
        guard !isBusy,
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
    private let capturer: any WindowContextCapturing
    private let inserter: any TextInserting
    private let clock: @Sendable () -> Date
    private let privacy = PrivacyGuard()
    private var detector = ChangeDetector()
    private var history = ConversationHistory()
    private var verifyCurrentPage: (@Sendable () async -> Bool)?
    private var dismissedFingerprint: String?
    private var isInserting = false
    private var consecutiveFailures = 0
    private var retryBackendAt = Date.distantPast
    // Retain only the current reply candidates for a brief typing burst. A matching
    // prefix can be extended locally after the conversation is rechecked.
    private var typingCandidates: (focus: UUID, transcript: String, responses: SuggestionBundle, expires: Date, patch: CGImage?)?
    private var transcript = ""
    private var bundleTranscriptFingerprint: String?
    private var nextAllowedCaptureAt: Date = .distantPast
    private var activeOperationTask: Task<Void, Never>?
    /// Bounded in-memory cache (keyed by opaque SHA-256 conversation+transcript hash) so returning to an unanswered chat
    /// restores suggestions immediately instead of staying silent. Wiped completely on `clearMemory()`, pause, quit, or secure/excluded focus.
    private var cachedBundles: [String: SuggestionBundle] = [:]
    private var cachedBundleOrder: [String] = []
    private static let maxCachedBundles = 8

    public init(
        config: AutospeakConfig = .init(),
        backend: any SuggestionBackend,
        capturer: any WindowContextCapturing,
        inserter: any TextInserting,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = config
        self.backend = backend
        self.capturer = capturer
        self.inserter = inserter
        self.clock = clock
        status = config.isEnabled ? .idle : .paused
    }

    private func revokeCurrentBundle() {
        verifyCurrentPage = nil
        currentBundle = nil
        bundleGenerationID = 0
        bundleTranscriptFingerprint = nil
        selectedSuggestionIndex = 0
        isGhostVisible = false
        previewedTruncatedSuggestion = nil
    }

    private func invalidate() {
        detector.invalidate()
        currentGenerationID = detector.generationID
        activeOperationTask?.cancel()
        activeOperationTask = nil
        isCapturing = false
        isGenerating = false
        awaitingDebounce = false
        updateStatus()
    }

    private func dismiss() {
        invalidate()
        transcript = ""
        revokeCurrentBundle()
        isDetailsOpen = false
        lastErrorMessage = nil
        latestComposerPatch = nil
        pendingManualCopyReply = nil
        updateStatus()
    }

    public func clearMemory() {
        activeSnapshot = nil
        activeApp = nil
        nextAllowedCaptureAt = .distantPast
        cachedBundles.removeAll()
        cachedBundleOrder.removeAll()
        history = ConversationHistory()
        contextSummary = nil
        typingCandidates = nil
        dismissedFingerprint = nil
        detector.reset()
        dismiss()
        memoryClearEpoch &+= 1
    }

    private func storeCachedBundle(_ bundle: SuggestionBundle, for cacheKey: String) {
        cachedBundles[cacheKey] = bundle
        cachedBundleOrder.removeAll { $0 == cacheKey }
        cachedBundleOrder.append(cacheKey)
        while cachedBundleOrder.count > Self.maxCachedBundles {
            let evicted = cachedBundleOrder.removeFirst()
            cachedBundles.removeValue(forKey: evicted)
        }
    }

    private func bundleCacheKey(conversationKey: String, transcriptFingerprint: String) -> String {
        ChangeDetector.fingerprint(conversationKey) + ":" + transcriptFingerprint
    }

    public func pause() { config.isEnabled = false }
    public func resume() { config.isEnabled = true }

    public func handleFocusUpdate(_ snapshot: FocusedComposerSnapshot?) async {
        guard let snapshot, case .allow(let app) = privacy.evaluate(snapshot: snapshot, config: config) else {
            clearMemory()
            return
        }
        let old = activeSnapshot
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
        if old?.focusToken != snapshot.focusToken || old.map(key) != key(snapshot) {
            history = ConversationHistory()
            contextSummary = nil
            typingCandidates = nil
        }
        activeSnapshot = snapshot
        activeApp = app
        if changed || old?.isEmpty != snapshot.isEmpty || old?.hasKeyboardFocus != snapshot.hasKeyboardFocus || old?.draft != snapshot.draft {
            dismissedFingerprint = nil
            dismiss()
            nextAllowedCaptureAt = .distantPast
            detector.onConversationChanged(key(snapshot))
            currentGenerationID = detector.generationID
            memoryClearEpoch &+= 1
        }
    }

    private func key(_ snapshot: FocusedComposerSnapshot) -> String {
        [snapshot.bundleIdentifier.lowercased(), snapshot.windowTitle, snapshot.browserURL ?? "", String(snapshot.windowID ?? 0)].joined(separator: "\u{0}")
    }

    private func matchesLiveFocus(_ snapshot: FocusedComposerSnapshot, requireInlineTarget: Bool) -> Bool {
        if let draft = snapshot.draft, !config.conversation.continueWhileTyping || !DraftCompletion.canComplete(draft) { return false }
        guard let revalidator = focusRevalidator else { return true }
        guard let live = revalidator(),
              case .allow = privacy.evaluate(snapshot: live, config: config)
        else { return false }
        if requireInlineTarget && !live.canSuggestInline { return false }
        return live.matchesFocusTarget(snapshot)
    }

    public func pollCaptureIfNeeded() async {
        guard config.conversation.automaticSuggestions || isGhostVisible, !isBusy, !isDetailsOpen else { return }
        guard clock() >= nextAllowedCaptureAt, clock() >= retryBackendAt else { return }
        await runOperation(.ambientGhost, force: false)
    }

    public var canReuseTypingCandidates: Bool {
        guard let candidates = typingCandidates, let snapshot = activeSnapshot,
              config.conversation.continueWhileTyping, candidates.focus == snapshot.focusToken,
              candidates.expires >= clock(), let draft = snapshot.draft else { return false }
        return candidates.responses.suggestions.contains { DraftCompletion.suffix(of: $0.text, after: draft) != nil }
    }

    private func inputForChangeDetection(_ snapshot: FocusedComposerSnapshot) -> String {
        guard let draft = snapshot.draft else { return transcript }
        return transcript + "\n" + ChangeDetector.fingerprint(draft)
    }

    /// Apply the same time, size and redaction policy on first read, after generation and on Tab.
    @discardableResult
    private func ingest(_ capture: CapturedWindowContext, for snapshot: FocusedComposerSnapshot) -> String {
        let result = history.read(capture, identity: ChangeDetector.fingerprint(key(snapshot)),
                                  now: clock(), settings: config.conversation)
        if result.summary != contextSummary { contextSummary = result.summary }
        transcript = result.text
        if let patch = capture.composerBackgroundPatch { latestComposerPatch = patch }
        let hash = ChangeDetector.fingerprint(ChangeDetector.normalizedTranscript(inputForChangeDetection(snapshot)))
        if dismissedFingerprint != hash { dismissedFingerprint = nil }
        if (transcript.isEmpty && snapshot.draft == nil) || (bundleTranscriptFingerprint != nil && bundleTranscriptFingerprint != hash) {
            detector.restartDebounce()
            revokeCurrentBundle()
        }
        verifyCurrentPage = capture.page?.verifyUnchanged
        return hash
    }

    private func samePage(as generation: UInt64) async -> Bool {
        guard bundleGenerationID == generation, currentBundle != nil, history.canReusePage(at: clock()),
              let verifyCurrentPage, await verifyCurrentPage() else { return false }
        return generation == detector.generationID && !Task.isCancelled && history.canReusePage(at: clock())
    }

    private func runOperation(_ mode: SuggestionRequestMode, force: Bool, prompt: String? = nil) async {
        let requireInlineTarget = (mode == .ambientGhost)
        guard !isInserting, let snapshot = activeSnapshot, (!requireInlineTarget || snapshot.canSuggestInline), let app = activeApp else { return }
        guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
            clearMemory()
            return
        }
        if force {
            dismissedFingerprint = nil
            invalidate()
            if mode != .steerOrAsk {
                revokeCurrentBundle()
            } else {
                isGhostVisible = false
            }
        } else if isBusy {
            return
        }

        isCapturing = true
        let op = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeRequest(snapshot: snapshot, app: app, mode: mode, force: force, prompt: prompt)
        }
        activeOperationTask = op
        await op.value
    }

    private func executeRequest(
        snapshot: FocusedComposerSnapshot,
        app: SupportedChatApp,
        mode: SuggestionRequestMode,
        force: Bool,
        prompt: String?
    ) async {
        let requireInlineTarget = (mode == .ambientGhost)
        var generation = detector.generationID
        var dispatchedHash: String?
        do {
            try Task.checkCancellation()
            if !force, await samePage(as: generation) {
                isCapturing = false
                activeOperationTask = nil
                guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                    clearMemory()
                    return
                }
                awaitingDebounce = false
                updateStatus()
                return
            }
            try Task.checkCancellation()
            let png = mode != .ambientGhost && config.attachScreenshotForDetails
            let needsImage = png || (latestComposerPatch == nil && !cachedBundles.isEmpty && snapshot.isEmpty)
            let capture = try await (needsImage ? capturer.captureContext(for: snapshot, includePNGData: png)
                                                : capturer.recheckText(for: snapshot))
            guard generation == detector.generationID, !Task.isCancelled else { return }
            isCapturing = false
            guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                clearMemory()
                return
            }
            let normalizedFingerprint = ingest(capture, for: snapshot)
            if !force && (!config.conversation.automaticSuggestions ||
                          (currentBundle != nil && bundleTranscriptFingerprint == normalizedFingerprint)) {
                awaitingDebounce = false
                updateStatus()
                return
            }
            guard !transcript.isEmpty || snapshot.draft != nil, normalizedFingerprint != dismissedFingerprint else {
                awaitingDebounce = false
                if force && transcript.isEmpty { lastErrorMessage = contextSummary?.label }
                updateStatus()
                return
            }

            try Task.checkCancellation()
            let now = clock()
            let convKey = key(snapshot)
            let baseHash = ChangeDetector.fingerprint(ChangeDetector.normalizedTranscript(transcript))
            if !force, let draft = snapshot.draft, canReuseTypingCandidates,
               let candidates = typingCandidates, candidates.transcript == baseHash {
                let predictions = DraftCompletion.continuations(candidates.responses, after: draft)
                currentBundle = predictions
                bundleGenerationID = currentGenerationID
                bundleTranscriptFingerprint = normalizedFingerprint
                latestComposerPatch = candidates.patch
                selectedSuggestionIndex = 0
                isGhostVisible = true
                awaitingDebounce = false
                updateStatus()
                return
            }
            let cacheKey = bundleCacheKey(conversationKey: convKey, transcriptFingerprint: normalizedFingerprint)
            let hash: String
            if force {
                awaitingDebounce = false
                hash = normalizedFingerprint
            } else {
                var decision = detector.evaluateCapture(
                    conversationKey: convKey,
                    rawTranscript: inputForChangeDetection(snapshot),
                    now: now,
                    config: config
                )
                // If user returned to an unanswered chat whose bundle was dismissed on focus switch,
                // restore from in-memory cache instantly (0ms, zero extra quota) or re-trigger instead of staying silent!
                if case .unchanged = decision, currentBundle == nil {
                    if let cached = cachedBundles[cacheKey] {
                        awaitingDebounce = false
                        currentGenerationID = detector.generationID
                        currentBundle = cached
                        bundleGenerationID = currentGenerationID
                        bundleTranscriptFingerprint = normalizedFingerprint
                        selectedSuggestionIndex = 0
                        isGhostVisible = snapshot.canSuggestInline && !cached.suggestions.isEmpty
                        updateStatus()
                        return
                    } else {
                        detector.forgetDispatched(conversationKey: convKey, transcriptHash: normalizedFingerprint)
                        decision = detector.evaluateCapture(
                            conversationKey: convKey,
                            rawTranscript: inputForChangeDetection(snapshot),
                            now: now,
                            config: config
                        )
                    }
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
            isGhostVisible = false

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
                screenshotPNGData: png ? capture.screenshotPNGData : nil
            )
            RuntimeDiagnostics.record("Coordinator", "Generating suggestions")
            let startedAt = clock()
            detector.markRequestStarted(now: startedAt)
            requestCount += 1
            isGenerating = true
            status = .generating(app)
            let response = try await backend.generateSuggestions(for: request)
            let bundle = snapshot.draft.map { DraftCompletion.continuations(response, after: $0) } ?? response
            guard generation == detector.generationID, !Task.isCancelled else { return }
            guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                clearMemory()
                return
            }
            // Incoming messages can arrive while the model is running, without a focus change.
            isCapturing = true
            let fresh = try await capturer.captureContext(for: snapshot, includePNGData: false)
            guard generation == detector.generationID, !Task.isCancelled else { return }
            guard matchesLiveFocus(snapshot, requireInlineTarget: requireInlineTarget) else {
                clearMemory()
                return
            }
            isCapturing = false
            activeOperationTask = nil
            isGenerating = false
            lastErrorMessage = nil
            consecutiveFailures = 0
            retryBackendAt = .distantPast
            guard ingest(fresh, for: snapshot) == normalizedFingerprint else {
                RuntimeDiagnostics.record("Coordinator", "Conversation changed during generation")
                revokeCurrentBundle()
                detector.restartDebounce()
                awaitingDebounce = true
                if isDetailsOpen { lastErrorMessage = "Conversation changed. Refresh to see new replies." }
                updateStatus()
                return
            }
            if let dispatchedHash {
                // The model's runtime already counts toward the minimum interval.
                detector.markRequestDispatched(transcriptHash: dispatchedHash, now: startedAt)
            }
            if mode == .ambientGhost && snapshot.draft == nil {
                storeCachedBundle(bundle, for: cacheKey)
            }
            if config.conversation.continueWhileTyping && mode == .ambientGhost {
                typingCandidates = (snapshot.focusToken, baseHash, response, clock().addingTimeInterval(30), latestComposerPatch)
            }
            RuntimeDiagnostics.record("Coordinator", "Suggestions received")
            currentBundle = bundle
            bundleGenerationID = generation
            bundleTranscriptFingerprint = normalizedFingerprint
            selectedSuggestionIndex = 0
            isGhostVisible = snapshot.canSuggestInline && !bundle.suggestions.isEmpty
            updateStatus()
        } catch {
            guard generation == detector.generationID, !Task.isCancelled else { return }
            let wasCapturing = isCapturing
            isCapturing = false
            activeOperationTask = nil
            isGenerating = false
            // Revoke stale replies on capture failure so old ghosts cannot re-activate after isCapturing clears.
            if wasCapturing {
                revokeCurrentBundle()
                nextAllowedCaptureAt = clock().addingTimeInterval(config.minimumRequestIntervalSeconds)
            } else {
                consecutiveFailures = min(consecutiveFailures + 1, 7)
                retryBackendAt = clock().addingTimeInterval(min(300, 5 * pow(2, Double(consecutiveFailures - 1))))
            }
            detector.markRequestFailed(now: clock())
            if wasCapturing {
                RuntimeDiagnostics.record("Coordinator", "Capture failed. Refocus the chat and check Screen Recording.", issue: true)
            } else {
                RuntimeDiagnostics.record("Coordinator", "Suggestion request failed. Check Codex in Settings.", issue: true)
            }
            lastErrorMessage = error.localizedDescription
            status = .error(error.localizedDescription)
        }
    }

    private func updateStatus() {
        guard let app = activeApp else {
            status = config.isEnabled ? .idle : .paused
            return
        }
        // Derive "Ready" strictly from the exact condition that makes acceptance possible (`activeGhostText != nil`).
        if activeGhostText != nil {
            status = .showingGhost(app: app, suggestionIndex: selectedSuggestionIndex, total: currentBundle?.suggestions.count ?? 0)
        } else {
            status = .watching(app)
        }
    }

    public func submitSteeringPrompt(_ prompt: String) async {
        guard isDetailsOpen, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        previewedTruncatedSuggestion = nil
        pendingManualCopyReply = nil
        await runOperation(.steerOrAsk, force: true, prompt: prompt)
    }

    @discardableResult
    public func acceptDisplayedSuggestion(_ token: DisplayedSuggestionToken, via edit: (any TextInserting)? = nil) async -> Bool {
        guard !isBusy,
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
        isInserting = true
        defer { isInserting = false }
        if await samePage(as: token.generationID) {
            guard matchesLiveFocus(snapshot, requireInlineTarget: true) else { return false }
            return await insert(token.text, into: snapshot, via: edit ?? inserter)
        }
        guard token.generationID == currentGenerationID, !Task.isCancelled else { return false }
        do {
            let fresh = try await capturer.recheckText(for: snapshot)
            guard token.generationID == currentGenerationID, matchesLiveFocus(snapshot, requireInlineTarget: true) else { return false }
            let original = bundleTranscriptFingerprint
            guard ingest(fresh, for: snapshot) == original else {
                lastErrorMessage = "Conversation changed. Refresh to see new replies."
                updateStatus()
                return false
            }
        } catch {
            if token.generationID == currentGenerationID {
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
        guard snapshot.canSuggestInline, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // Preserve the exact displayed text if this editor does not confirm the edit.
        isGhostVisible = false
        let ok = await edit.insertText(text, into: snapshot)
        guard activeSnapshot?.focusToken == snapshot.focusToken,
              matchesLiveFocus(snapshot, requireInlineTarget: false)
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
        pendingManualCopyReply = nil
    }

    public func keyAction(for event: KeyboardStateMachine.KeyEvent, isGhostTruncated: Bool = false) -> KeyboardStateMachine.KeyAction {
        var machine = KeyboardStateMachine()
        machine.isAllowedContext = activeApp != nil
        machine.canInsertInline = activeSnapshot?.canSuggestInline == true && activeSnapshot?.hasKeyboardFocus == true
        machine.isGhostVisible = isGhostVisible && !isBusy && bundleGenerationID == currentGenerationID
        machine.isGhostTruncated = isGhostTruncated
        machine.isDetailsOpen = isDetailsOpen
        machine.selectedSuggestionIndex = selectedSuggestionIndex
        machine.suggestions = (bundleGenerationID == currentGenerationID && !isBusy) ? (currentBundle?.suggestions.map(\.text) ?? []) : []
        return machine.handle(event)
    }

    @discardableResult
    public func handleKeyEvent(
        _ event: KeyboardStateMachine.KeyEvent,
        expectedToken: DisplayedSuggestionToken? = nil,
        isGhostTruncated: Bool = false,
        via edit: (any TextInserting)? = nil
    ) async -> KeyboardStateMachine.KeyAction {
        if case .tab = event, let expectedToken {
            if isCapturing && isGhostVisible { await activeOperationTask?.value }
            guard isGhostVisible, currentDisplayedTokens.contains(expectedToken) else { return .passThrough }
        }
        let action = keyAction(for: event, isGhostTruncated: isGhostTruncated)
        switch action {
        case .consumeAndAcceptSuggestion(let index, let text):
            if let expectedToken {
                guard expectedToken.text == text, displayedToken(forSuggestionAt: index) == expectedToken else { return .passThrough }
                _ = await acceptDisplayedSuggestion(expectedToken, via: edit)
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
            if let suggestions = currentBundle?.suggestions, suggestions.indices.contains(index), suggestions[index].text == text {
                previewedTruncatedSuggestion = suggestions[index]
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
            selectedSuggestionIndex = index
            updateStatus()
        case .consumeAndToggleDetails:
            isDetailsOpen.toggle()
            if isDetailsOpen {
                previewedTruncatedSuggestion = nil
                pendingManualCopyReply = nil
                await runOperation(.moreDetails, force: true)
            } else {
                // Closing Details cleanly clears stale state and returns to Watching (never "Ready" with nil activeGhostText).
                previewedTruncatedSuggestion = nil
                pendingManualCopyReply = nil
                invalidate()
                revokeCurrentBundle()
                updateStatus()
            }
        case .consumeAndRefresh:
            previewedTruncatedSuggestion = nil
            pendingManualCopyReply = nil
            // When Details is open, Refresh refreshes More Details (even with a non-empty draft!).
            let refreshMode: SuggestionRequestMode = isDetailsOpen ? .moreDetails : .ambientGhost
            await runOperation(refreshMode, force: true)
        case .dismissGhostAndPassThrough:
            if event == .escape {
                dismissedFingerprint = bundleTranscriptFingerprint
                typingCandidates = nil
            }
            dismiss()
        case .passThrough:
            switch event {
            case .escape, .returnOrEnter, .otherPrintableOrEditingKey, .mouseClick, .scrollOrWindowMoved:
                if isBusy { dismiss() }
            default: break
            }
        }
        return action
    }
}
