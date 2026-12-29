import Foundation
import os

/// Drain even a rejected response so the child cannot block on a full pipe.
/// A partial JSON prefix is never a successful reply.
final class CLIOutput: Sendable {
    static let limit = 1_048_576
    private let bytes = OSAllocatedUnfairLock<Data?>(initialState: Data())
    func append(_ chunk: ArraySlice<UInt8>) {
        bytes.withLock { data in
            guard let size = data?.count, chunk.count <= Self.limit - size else { data = nil; return }
            data?.append(contentsOf: chunk)
        }
    }
    var data: Data? { bytes.withLock { $0 } }
}

enum CLIError: Error, LocalizedError, Equatable {
    case unavailable(ReplyProvider), chooseModel(ReplyProvider), failed(ReplyProvider), missingModel, invalid, timedOut
    var errorDescription: String? {
        switch self {
        case .unavailable(let p): "Choose a trusted \(p.title) executable in Models."
        case .chooseModel(let p): "Enter a valid \(p.title) model ID in Models."
        case .failed(let p): "\(p.title) couldn’t generate a reply. Check the model and sign-in."
        case .missingModel: "Install the model in Ollama or select an installed model."
        case .invalid: "No usable reply. Try another model."
        case .timedOut: "Request timed out. Select Refresh to retry."
        }
    }
}

struct TextInvocation {
    let arguments: [String]
    let input: Data
    let provider: ReplyProvider
    let model: String?

    init(config: AutospeakConfig, request: SuggestionRequest, directory: URL) throws {
        provider = config.provider
        model = config.providerModel.flatMap { $0.isEmpty ? nil : $0 }
        guard provider != .codex, provider.acceptsModel(model) else { throw CLIError.chooseModel(provider) }
        let modelFlags = model.map { ["--model", $0] } ?? []
        let format = request.mode == .ambientGhost
            ? #"{"suggestions":["first reply","second reply","third reply"]}"#
            : #"{"suggestions":[{"text":"reply","tone":"tone"}],"topicSummary":"summary","terms":[{"term":"term","explanation":"meaning"}],"answerToUserQuestion":null}"#
        let output = "Return only a JSON object of this shape. Use real replies, [] for no terms, and a string for an answer if requested.\n" + format
        var text = PromptSanitizer.buildPrompt(for: request, customStylePrompt: config.customStylePrompt)
        switch provider {
        case .codex:
            throw CLIError.unavailable(provider)
        case .claude:
            // --bare skips the user's sign-in. Disable individual capabilities
            // while leaving account selection to the CLI.
            arguments = ["--print", "--output-format", "json", "--tools", "",
                         "--no-session-persistence", "--strict-mcp-config", "--disable-slash-commands",
                         "--setting-sources", "", "--settings", #"{"disableAllHooks":true,"autoMemoryEnabled":false}"#,
                         "--max-turns", "1", "--system-prompt", output] + modelFlags
        case .gemini:
            let policy = directory.appendingPathComponent("text-only.toml")
            try Data("[[rule]]\ntoolName = \"*\"\ndecision = \"deny\"\npriority = 999\n".utf8)
                .write(to: policy, options: .withoutOverwriting)
            arguments = ["--output-format", "json", "--admin-policy", policy.path, "--extensions", "none",
                         "--allowed-mcp-server-names", "autospeak-no-servers", "--prompt", "Return the requested JSON only."] + modelFlags
            // Gemini expands at-file references before its model sees the text.
            text = text.replacingOccurrences(of: "@", with: #"\u0040"#)
        case .copilot:
            // Piped input selects noninteractive mode. Limit the catalog to
            // the question tool, then disable that tool for this invocation.
            arguments = ["--silent", "--stream=off", "--no-color", "--output-format=text",
                         "--available-tools=ask_user", "--no-ask-user", "--disable-builtin-mcps",
                         "--deny-tool=read,write,shell,url,memory", "--no-custom-instructions",
                         "--disable-client-telemetry", "--sync-session=off", "--log-level=none",
                         "--no-auto-update"] + modelFlags
            text = text.replacingOccurrences(of: "@", with: #"\u0040"#)
        case .ollama:
            guard let model else { throw CLIError.chooseModel(provider) }
            arguments = ["run", model, "--format", "json", "--hidethinking", "--nowordwrap"]
            // A vision-capable Ollama CLI can attach local paths found in stdin.
            // Escape extension separators even in quotes and multiline input.
            text = text.replacingOccurrences(of: #"\.(?=[a-zA-Z0-9])"#, with: #"\\u002e"#,
                                             options: .regularExpression)
        case .lmStudio:
            guard let model else { throw CLIError.chooseModel(provider) }
            arguments = ["chat", model, "--ttl", "90", "--prompt", "Return the requested JSON only."]
        case .llm:
            arguments = ["prompt", "--no-log", "--no-stream"] + modelFlags
        }
        input = Data((output + "\n" + text + "\n").utf8)
    }

    // Allow terminal decoration around a single response. Never search logs
    // for a JSON substring or strip control sequences inside a reply.
    private func payload(_ stdout: String) throws -> String {
        guard let start = stdout.firstIndex(where: { $0 == "{" || $0 == "`" }),
              let end = stdout.lastIndex(where: { $0 == "}" || $0 == "`" }), start <= end else {
            throw CLIError.invalid
        }
        func withoutProgress(_ fragment: Substring) -> String {
            guard !fragment.isEmpty else { return "" }
            let spinner = CharacterSet(charactersIn: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
            return String(fragment)
                .replacingOccurrences(of: #"\x1B\[\??[0-9;]*[A-HJKmhl]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(spinner))
        }
        let prefix = withoutProgress(stdout[..<start])
        guard prefix.isEmpty || (provider == .gemini && prefix == "Loaded cached credentials."),
              withoutProgress(stdout[stdout.index(after: end)...]).isEmpty else { throw CLIError.invalid }
        let body = String(stdout[start...end])
        guard provider == .gemini || provider == .claude else { return body }
        guard let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else {
            throw CLIError.invalid
        }
        if let error = object["error"], !(error is NSNull) { throw CLIError.failed(provider) }
        if let refusal = object["refusal"], !(refusal is NSNull) { throw CLIError.invalid }
        if provider == .gemini {
            guard let response = object["response"] as? String else { throw CLIError.invalid }
            return response
        }
        // A zero exit status alone cannot establish a completed Claude turn.
        guard object["type"] as? String == "result", let subtype = object["subtype"] as? String,
              let failed = object["is_error"] as? NSNumber,
              CFGetTypeID(failed) == CFBooleanGetTypeID() else { throw CLIError.invalid }
        guard subtype == "success", !failed.boolValue else { throw CLIError.failed(provider) }
        if let reason = object["stop_reason"], !(reason is NSNull) {
            guard let value = reason as? String, ["end_turn", "stop_sequence"].contains(value) else { throw CLIError.invalid }
        }
        guard let result = object["result"] as? String else { throw CLIError.invalid }
        return result
    }

    func parse(_ bytes: Data, config: AutospeakConfig, request: SuggestionRequest) throws -> SuggestionBundle {
        guard !bytes.isEmpty, bytes.count <= CLIOutput.limit,
              let stdout = String(data: bytes, encoding: .utf8) else { throw CLIError.invalid }
        var text = try payload(stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n")
        if text.hasPrefix("```json\n") || text.hasPrefix("```\n"), text.hasSuffix("\n```") {
            text = String(text.drop(while: { $0 != "\n" }).dropLast(4))
        }
        guard let output = try? CodexBackend.validatedResponse(Data(text.utf8), request: request, config: config) else {
            throw CLIError.invalid
        }
        return output
    }
}

/// A configuration change cancels the active coordinator request. Each
/// invocation still owns an immutable provider, executable and model.
public final class CLIBackend: SuggestionBackend, Sendable {
    private let config: OSAllocatedUnfairLock<AutospeakConfig>
    public init(config: AutospeakConfig) { self.config = .init(initialState: config) }
    public func updateConfig(_ value: AutospeakConfig) { config.withLock { $0 = value } }

    public func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        try await generateSuggestions(for: request, now: { .now }, runner: { FoundationCodexProcessRunner(textOutput: $0) })
    }

    func generateSuggestions(for request: SuggestionRequest, now: @Sendable () -> ContinuousClock.Instant,
                             runner: @Sendable (CLIOutput) -> any CodexProcessRunning) async throws -> SuggestionBundle {
        try Task.checkCancellation()
        let cfg = config.withLock { $0 }
        guard cfg.isEnabled else { throw CancellationError() }
        let codex = CodexBackend(config: cfg)
        if cfg.provider == .codex { return try await codex.generateSuggestions(for: request) }

        // Share the runner's one-day cap across the entire request, including Ollama's model check.
        guard cfg.codexTimeoutSeconds.isFinite, cfg.codexTimeoutSeconds > 0 else { throw CLIError.timedOut }
        let deadline = now().advanced(by: .seconds(min(cfg.codexTimeoutSeconds, 86_400)))
        guard let executable = cfg.provider.executable(custom: cfg.providerExecutable) else {
            try Task.checkCancellation()
            throw CLIError.unavailable(cfg.provider)
        }
        return try await codex.withRequestDirectory { directory in
            @discardableResult
            func remainingTime() throws -> TimeInterval {
                try Task.checkCancellation()
                let remaining = now().duration(to: deadline)
                guard remaining > .zero else { throw CLIError.timedOut }
                return remaining / .seconds(1)
            }

            let command = try TextInvocation(config: cfg, request: request, directory: directory)
            func invoke(_ arguments: [String], input: Data) async throws -> (Int32, Data?) {
                let output = CLIOutput()
                let timeout = try remainingTime()
                let status: Int32
                do {
                    status = try await runner(output).run(
                        executable: executable, arguments: arguments, stdin: input, directory: directory,
                        timeout: timeout).status
                } catch {
                    try remainingTime()
                    switch error {
                    case is CancellationError: throw error
                    case AutospeakError.codexTimedOut: throw CLIError.timedOut
                    default: throw CLIError.failed(cfg.provider)
                    }
                }
                // A process can exit before expiry while its pipes finish draining after it.
                try remainingTime()
                return (status, output.data)
            }
            if command.provider == .ollama, let model = command.model {
                // An unknown name makes 'ollama run' initiate a download.
                guard try await invoke(["show", model], input: Data()).0 == 0 else { throw CLIError.missingModel }
            }
            let (status, bytes) = try await invoke(command.arguments, input: command.input)
            guard status == 0 else { throw CLIError.failed(cfg.provider) }
            guard let bytes else { throw CLIError.invalid }
            let bundle = try command.parse(bytes, config: cfg, request: request)
            try remainingTime()
            return bundle
        }
    }

    public static func checkSignIn(_ config: AutospeakConfig) async -> Bool {
        let codex = CodexBackend(config: config)
        if config.provider == .codex { return await codex.checkLoginStatus() }
        guard config.provider == .claude, let cli = config.provider.executable(custom: config.providerExecutable) else { return false }
        do {
            return try await codex.withRequestDirectory { dir in
                let runner = FoundationCodexProcessRunner(textOutput: CLIOutput())
                return try await runner.run(executable: cli, arguments: ["auth", "status"], stdin: Data(),
                                            directory: dir, timeout: 6).status == 0
            }
        } catch { return false }
    }
}
