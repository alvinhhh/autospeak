import Foundation

public struct KeyboardStateMachine: Sendable {
    public static let numberedReplyLimit = 5

    public struct KeyModifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let option = Self(rawValue: 1)
        public static let command = Self(rawValue: 2)
        public static let control = Self(rawValue: 4)
        public static let shift = Self(rawValue: 8)
        public static let function = Self(rawValue: 16)
    }

    public enum KeyEvent: Equatable, Sendable {
        case tab(modifiers: KeyModifiers), keyD(modifiers: KeyModifiers), keyR(modifiers: KeyModifiers)
        case numberKey(Int, modifiers: KeyModifiers)
        case escape, returnOrEnter, otherPrintableOrEditingKey, mouseClick, scrollOrWindowMoved

        /// macOS owns these shortcuts, including the Control variant for copying a capture.
        public var isScreenshotShortcut: Bool {
            guard case .numberKey(3...5, let modifiers) = self else { return false }
            return modifiers == [.command, .shift] || modifiers == [.command, .shift, .control]
        }
    }

    public enum KeyAction: Equatable, Sendable {
        case passThrough
        case consumeAndAcceptSuggestion(index: Int, text: String)
        case consumeAndPreviewTruncated(index: Int, text: String)
        case consumeAndCycleSuggestion(newIndex: Int, text: String)
        case consumeAndToggleDetails
        case consumeAndRefresh
        case dismissGhostAndPassThrough

        public var consumesKey: Bool {
            switch self {
            case .passThrough, .dismissGhostAndPassThrough: return false
            case .consumeAndAcceptSuggestion, .consumeAndPreviewTruncated, .consumeAndCycleSuggestion,
                 .consumeAndToggleDetails, .consumeAndRefresh: return true
            }
        }
    }

    public var isAllowedContext = false
    public var canInsertInline = false
    public var isGhostVisible = false
    /// True when the displayed inline ghost text was truncated with an ellipsis and cannot be fully read inline.
    public var isGhostTruncated = false
    public var isDetailsOpen = false
    public var suggestions: [String] = []
    public var selectedSuggestionIndex = 0
    public init() {}

    /// A zero target at the session tap is usable only with independent foreground confirmation.
    public static func matchesDestination(target: Int64, expected: Int32, active: Bool) -> Bool {
        expected > 0 && (target == Int64(expected) || (target == 0 && active))
    }

    public mutating func handle(_ event: KeyEvent) -> KeyAction {
        guard isAllowedContext, !event.isScreenshotShortcut else { return .passThrough }
        switch event {
        case .keyD(.option): return .consumeAndToggleDetails
        case .keyR(.option): return .consumeAndRefresh
        case .tab(let mods):
            guard isGhostVisible, canInsertInline, suggestions.indices.contains(selectedSuggestionIndex) else { return .passThrough }
            if mods.isEmpty {
                // Never blindly insert unseen truncated text; open Details showing this exact full reply instead.
                if isGhostTruncated {
                    let fullText = suggestions[selectedSuggestionIndex]
                    guard !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .passThrough }
                    isGhostVisible = false
                    return .consumeAndPreviewTruncated(index: selectedSuggestionIndex, text: fullText)
                }
                return accept(selectedSuggestionIndex)
            }
            guard mods == .option, suggestions.count > 1 else { return .passThrough }
            selectedSuggestionIndex = (selectedSuggestionIndex + 1) % suggestions.count
            // Clear inline acceptance eligibility until the newly selected row has actually been rendered and measured.
            isGhostVisible = false
            return .consumeAndCycleSuggestion(newIndex: selectedSuggestionIndex, text: suggestions[selectedSuggestionIndex])
        case .numberKey(let number, []) where isDetailsOpen && canInsertInline && (1...Self.numberedReplyLimit).contains(number):
            let action = accept(number - 1)
            if action.consumesKey { return action }
            // A number without a matching reply is ordinary typing.
            fallthrough
        default:
            // Typing or deleting in the host also invalidates numbered replies
            // when Details is open without an inline preview.
            guard isGhostVisible || isDetailsOpen else { return .passThrough }
            isGhostVisible = false
            isDetailsOpen = false
            return .dismissGhostAndPassThrough
        }
    }

    private mutating func accept(_ index: Int) -> KeyAction {
        guard suggestions.indices.contains(index), !suggestions[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .passThrough }
        isGhostVisible = false
        isDetailsOpen = false
        return .consumeAndAcceptSuggestion(index: index, text: suggestions[index])
    }
}
