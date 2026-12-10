import Combine
import os

/// System logs and the diagnostic shown in Settings accept only fixed messages.
@MainActor public final class RuntimeDiagnostics: ObservableObject {
    public static let shared = RuntimeDiagnostics()
    private nonisolated static let transitions = OSAllocatedUnfairLock(initialState: [String: String]())
    @Published public private(set) var lastIssue: String?

    public nonisolated static func record(_ category: StaticString, _ message: StaticString, issue: Bool = false) {
        let name = category.description
        let label = message.description
        let changed = transitions.withLock {
            guard $0[name] != label else { return false }
            $0[name] = label
            return true
        }
        guard changed else { return }
        Logger(subsystem: "com.alvin.autospeak", category: name).notice("\(label, privacy: .public)")
        if issue {
            Task { @MainActor in shared.lastIssue = label }
        }
    }
}
