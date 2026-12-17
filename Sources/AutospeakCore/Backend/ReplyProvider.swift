import Foundation

/// The CLI also serves Details when inline replies use the bundled model.
public enum ReplyProvider: String, CaseIterable, Codable, Sendable {
    case codex, claude, gemini, copilot, ollama, lmStudio, llm

    public var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .gemini: "Gemini CLI"
        case .copilot: "GitHub Copilot"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .llm: "LLM"
        }
    }
    public var command: String { self == .lmStudio ? "lms" : rawValue }
    public var requiresModel: Bool { self == .ollama || self == .lmStudio || self == .llm }
    public var modelHint: String {
        switch self {
        case .codex: "Codex default"
        case .claude: "Default, sonnet or opus"
        case .gemini: "Gemini default"
        case .copilot: "Copilot default or auto"
        case .ollama: "Model from ollama list"
        case .lmStudio: "Model from lms ls"
        case .llm: "Model from llm models"
        }
    }

    public func acceptsModel(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return !requiresModel }
        return CodexModel.isValidID(value) && !value.hasPrefix("/") &&
            !value.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }

    func searchPaths(home: URL) -> [String] {
        var paths = [String]()
        if self == .codex { paths.append("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex") }
        if self == .lmStudio { paths.append(home.appendingPathComponent(".lmstudio/bin/lms").path) }
        if self == .ollama { paths.append("/Applications/Ollama.app/Contents/Resources/ollama") }
        return paths + [home.appendingPathComponent(".local/bin/" + command).path,
                        "/opt/homebrew/bin/" + command, "/usr/local/bin/" + command]
    }

    public func executable(custom: String?) -> URL? {
        let paths = custom.map { [$0] } ?? searchPaths(home: FileManager.default.homeDirectoryForCurrentUser)
        return paths.lazy.compactMap { CodexBackend.isTrustedExecutablePath($0) }.first
    }
}
