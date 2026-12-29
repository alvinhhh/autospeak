import Foundation

/// At most one retry for a failed inline request. Keys are existing
/// conversation and input fingerprints, never messages or provider output.
struct AutomaticReplyFailures {
    struct Key: Equatable {
        let chat: String
        let input: String
        let onDevice: Bool
    }

    enum Repair { case localModel, executable, signIn }

    private struct Failure {
        let key: Key
        let retryAt: Date
        let repair: Repair?
    }

    private static let capacity = 8
    private var recent: [Failure] = []

    var isEmpty: Bool { recent.isEmpty }

    func blocks(_ key: Key, at now: Date) -> Bool {
        recent.contains { $0.key == key && now < $0.retryAt }
    }

    mutating func succeeded(_ key: Key) {
        recent.removeAll { $0.key == key }
    }

    mutating func recover(_ repair: Repair) -> [Key] {
        let keys = recent.compactMap { item -> Key? in
            if item.repair == repair || (repair == .signIn && item.repair == .executable) { return item.key }
            return nil
        }
        recent.removeAll { keys.contains($0.key) }
        return keys
    }

    mutating func failed(_ key: Key, error: Error, retryAt: Date = .distantPast) {
        let repeated = recent.contains { $0.key == key }
        recent.removeAll { $0.key == key }
        if recent.count >= Self.capacity { recent.removeFirst() }
        let repair: Repair?
        switch error {
        case LocalModelFailure.unavailable, LocalModelFailure.inference: repair = .localModel
        case CLIError.unavailable, AutospeakError.codexNotFound: repair = .executable
        case CLIError.failed, AutospeakError.codexNotAuthenticated: repair = .signIn
        default: repair = nil
        }
        let next = repeated || Self.requiresAction(error) ? Date.distantFuture : retryAt
        recent.append(Failure(key: key, retryAt: next, repair: repair))
    }

    private static func requiresAction(_ error: Error) -> Bool {
        switch error {
        case CLIError.chooseModel, CLIError.unavailable, CLIError.missingModel,
             AutospeakError.codexNotFound, AutospeakError.codexNotAuthenticated, AutospeakError.codexFailed,
             AutospeakError.privacyBlocked, LocalModelFailure.unavailable:
            return true
        default: return false
        }
    }
}
