import Combine
import CoreGraphics
import Foundation

@MainActor public final class AutospeakCoordinator: ObservableObject {
    @Published public var config: AutospeakConfig {
        didSet {
            if oldValue != config {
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

    public var isBusy: Bool { isCapturing || isGenerating }

    public var activeGhostText: String? {
        guard isGhostVisible, !isBusy,
              bundleGenerationID == currentGenerationID,
              activeSnapshot?.isEmpty == true,
              let suggestions = currentBundle?.suggestions,
              suggestions.indices.contains(selectedSuggestionIndex)
        else { return nil }
        let text = suggestions[selectedSuggestionIndex].text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    public var activeDisplayedToken: DisplayedSuggestionToken? {
        guard isGhostVisible else { return nil }
        return displayedToken(forSuggestionAt: selectedSuggestionIndex)
    }

    public func displayedToken(forSuggestionAt index: Int) -> DisplayedSuggestionToken? {
        guard !isBusy,
              bundleGenerationID == currentGenerationID,
              let snapshot = activeSnapshot,
              snapshot.isEmpty,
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
              snapshot.isEmpty,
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
        activeSnapshot = snapshot
        activeApp = app
        if changed || old?.isEmpty != snapshot.isEmpty {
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

    private func matchesLiveFocus(_ snapshot: FocusedComposerSnapshot, requireEmpty: Bool) -> Bool {
        guard let revalidator = focusRevalidator else { return true }
        guard let live = revalidator(),
              case .allow = privacy.evaluate(snapshot: live, config: config)
        else { return false }
        if requireEmpty && !live.isEmpty { return false }
        return live.matchesFocusTarget(snapshot)
    }

    public func pollCaptureIfNeeded() async {
        guard !isBusy, !isDetailsOpen else { return }
        guard clock() >= nextAllowedCaptureAt else { return }
        await runOperation(.ambientGhost, force: false)
    }

    private func runOperation(_ mode: SuggestionRequestMode, force: Bool, prompt: String? = nil) async {
        let requireEmpty = (mode == .ambientGhost)
        guard let snapshot = activeSnapshot, (!requireEmpty || snapshot.isEmpty), let app = activeApp else { return }
        guard matchesLiveFocus(snapshot, requireEmpty: requireEmpty) else {
            clearMemory()
            return
        }
        if force {
            invalidate()
            if mode != .steerOrAsk {
                revokeCurrentBundle()
            } else {
                isGhostVisible = false
            }
        } else if isBusy {
            return
        }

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
        let requireEmpty = (mode == .ambientGhost)
        var generation = detector.generationID
        var dispatchedHash: String?
        do {
            try Task.checkCancellation()
            let png = mode != .ambientGhost && config.attachScreenshotForDetails
            var data: Data?
            if mode != .steerOrAsk || transcript.isEmpty {
                isCapturing = true
                let capture = try await capturer.captureContext(for: snapshot, includePNGData: png)
                guard generation == detector.generationID, !Task.isCancelled else { return }
                isCapturing = false
                guard matchesLiveFocus(snapshot, requireEmpty: requireEmpty) else {
                    clearMemory()
                    return
                }
                let redacted = privacy.redactSensitivePatterns(in: capture.transcript)
                let captureFingerprint = ChangeDetector.fingerprint(
                    ChangeDetector.normalizedTranscript(redacted)
                )
                // Revoke any existing bundle immediately if captured text changed or became empty!
                if redacted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    (bundleTranscriptFingerprint != nil && bundleTranscriptFingerprint != captureFingerprint)
                {
                    detector.restartDebounce()
                    revokeCurrentBundle()
                }
                transcript = redacted
                latestComposerPatch = capture.composerBackgroundPatch
                data = png ? capture.screenshotPNGData : nil
            }

            try Task.checkCancellation()
            let now = clock()
            let convKey = key(snapshot)
            let normalizedFingerprint = ChangeDetector.fingerprint(ChangeDetector.normalizedTranscript(transcript))
            let cacheKey = bundleCacheKey(conversationKey: convKey, transcriptFingerprint: normalizedFingerprint)
            let hash: String
            if force {
                awaitingDebounce = false
                hash = normalizedFingerprint
            } else {
                var decision = detector.evaluateCapture(
                    conversationKey: convKey,
                    rawTranscript: transcript,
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
                        isGhostVisible = (activeSnapshot?.isEmpty == true) && !(cached.suggestions.first?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        updateStatus()
                        return
                    } else {
                        detector.forgetDispatched(conversationKey: convKey, transcriptHash: normalizedFingerprint)
                        decision = detector.evaluateCapture(
                            conversationKey: convKey,
                            rawTranscript: transcript,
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
                    awaitingDebounce = !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                mode: mode,
                userSteeringPrompt: prompt.map(privacy.redactSensitivePatterns),
                personaStyle: config.personaStyle,
                screenshotPNGData: data
            )
            RuntimeDiagnostics.record("Coordinator", "Generating suggestions")
            isGenerating = true
            status = .generating(app)
            let bundle = try await backend.generateSuggestions(for: request)
            guard generation == detector.generationID, !Task.isCancelled else { return }
            guard matchesLiveFocus(snapshot, requireEmpty: requireEmpty) else {
                clearMemory()
                return
            }
            activeOperationTask = nil
            isGenerating = false
            lastErrorMessage = nil
            if let dispatchedHash {
                detector.markRequestDispatched(transcriptHash: dispatchedHash, now: clock())
            }
            if mode == .ambientGhost {
                storeCachedBundle(bundle, for: cacheKey)
            }
            RuntimeDiagnostics.record("Coordinator", "Suggestions received")
            currentBundle = bundle
            bundleGenerationID = generation
            bundleTranscriptFingerprint = normalizedFingerprint
            selectedSuggestionIndex = 0
            isGhostVisible = (activeSnapshot?.isEmpty == true) && !(bundle.suggestions.first?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            updateStatus()
        } catch {
            guard generation == detector.generationID else { return }
            let wasCapturing = isCapturing
            isCapturing = false
            activeOperationTask = nil
            isGenerating = false
            // Revoke stale replies on capture failure so old ghosts cannot re-activate after isCapturing clears.
            if wasCapturing {
                revokeCurrentBundle()
                nextAllowedCaptureAt = clock().addingTimeInterval(config.minimumRequestIntervalSeconds)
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
    public func acceptDisplayedSuggestion(_ token: DisplayedSuggestionToken) async -> Bool {
        guard !isBusy,
              token.generationID == currentGenerationID,
              token.generationID == bundleGenerationID,
              let snapshot = activeSnapshot,
              snapshot.isEmpty,
              snapshot.focusToken == token.focusToken,
              matchesLiveFocus(snapshot, requireEmpty: true)
        else { return false }

        let matchesBundle = currentBundle?.suggestions.contains(where: { $0.id == token.suggestionID && $0.text == token.text }) == true
        let matchesPreview = previewedTruncatedSuggestion.map { $0.id == token.suggestionID && $0.text == token.text } == true
        guard matchesBundle || matchesPreview else { return false }
        return await insert(token.text, into: snapshot)
    }

    public func acceptSuggestion(at index: Int) async {
        guard let token = displayedToken(forSuggestionAt: index) else { return }
        _ = await acceptDisplayedSuggestion(token)
    }

    @discardableResult
    private func insert(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        guard snapshot.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // Hide ghost immediately while attempting strictly element-bound AX insertion, preserving the reply for recovery if unsupported.
        isGhostVisible = false
        let ok = await inserter.insertText(text, into: snapshot)
        guard activeSnapshot?.focusToken == snapshot.focusToken,
              matchesLiveFocus(snapshot, requireEmpty: false)
        else { return ok }
        if ok {
            dismiss()
            return true
        }
        // Preserve the reply and open Details with a one-click Copy banner instead of silently losing the reply!
        pendingManualCopyReply = text
        isDetailsOpen = true
        lastErrorMessage = "Direct insertion isn't supported by this composer — use Copy below."
        status = .error("Direct insertion unsupported — use Copy in Details")
        return false
    }

    public func clearPendingManualCopy() {
        pendingManualCopyReply = nil
    }

    public func keyAction(for event: KeyboardStateMachine.KeyEvent, isGhostTruncated: Bool = false) -> KeyboardStateMachine.KeyAction {
        var machine = KeyboardStateMachine()
        machine.isAllowedContext = activeApp != nil
        machine.isComposerEmpty = activeSnapshot?.isEmpty == true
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
        isGhostTruncated: Bool = false
    ) async -> KeyboardStateMachine.KeyAction {
        if case .tab = event, let expectedToken {
            if isCapturing && isGhostVisible { await activeOperationTask?.value }
            guard isGhostVisible, currentDisplayedTokens.contains(expectedToken),
                  let snapshot = activeSnapshot, matchesLiveFocus(snapshot, requireEmpty: true)
            else { return .passThrough }
        }
        let action = keyAction(for: event, isGhostTruncated: isGhostTruncated)
        switch action {
        case .consumeAndAcceptSuggestion(let index, let text):
            if let expectedToken {
                guard expectedToken.text == text else { return .passThrough }
                _ = await acceptDisplayedSuggestion(expectedToken)
            } else if let token = displayedToken(forSuggestionAt: index), token.text == text {
                _ = await acceptDisplayedSuggestion(token)
            }
        case .consumeAndPreviewTruncated(let index, let text):
            // Validate expectedToken when provided so preview always matches the exact displayed row.
            if let expectedToken {
                guard expectedToken.generationID == bundleGenerationID,
                      expectedToken.focusToken == activeSnapshot?.focusToken,
                      expectedToken.text == text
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
