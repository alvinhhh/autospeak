import Foundation

public enum CodexSpeed: String, Codable, CaseIterable, Sendable {
    case standard
    case fast = "priority"
    case ultrafast

    public var title: String {
        switch self {
        case .standard: "Standard"
        case .fast: "Fast"
        case .ultrafast: "Ultrafast"
        }
    }
}

/// Use the models advertised by the same local Codex installation as the request runner.
/// Absence of the cache leaves the CLI default and manual model IDs available.
public struct CodexModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let speeds: [CodexSpeed]

    public static func isValidID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && !value.hasPrefix("-") && !value.hasPrefix("/") &&
            value.range(of: #"[^A-Za-z0-9._:/-]"#, options: .regularExpression) == nil &&
            !value.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }

    public static func available() -> [CodexModel] {
        let home: URL
        if let location = ProcessInfo.processInfo.environment["CODEX_HOME"], !location.isEmpty {
            guard let trusted = FoundationCodexProcessRunner.resolveTrustedOwnedDirectory(location) else { return [] }
            home = trusted
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        }
        let url = home.appendingPathComponent("models_cache.json")
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let bytes = info.fileSize, bytes <= 4_194_304,
              let data = try? Data(contentsOf: url) else { return [] }
        return parse(data)
    }

    static func parse(_ data: Data) -> [CodexModel] {
        guard let cache = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = cache["models"] as? [Any] else { return [] }
        var seen = Set<String>()
        return rows.compactMap { entry in
            guard let row = entry as? [String: Any], row["visibility"] as? String == "list",
                  let id = row["slug"] as? String, isValidID(id), seen.insert(id).inserted else { return nil }
            let name = PromptSanitizer.sanitizeSingleLinePreserveEmoji(row["display_name"] as? String ?? id)
            let tiers = (row["service_tiers"] as? [Any] ?? []).compactMap {
                ($0 as? [String: Any])?["id"] as? String
            }
            return .init(id: id, name: name.isEmpty || name.count > 80 ? id : name,
                         speeds: CodexSpeed.allCases.filter { $0 == .standard || tiers.contains($0.rawValue) })
        }
    }
}
