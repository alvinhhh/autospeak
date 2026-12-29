import Foundation
import os
import XCTest
@testable import AutospeakCore

@MainActor final class CLIBackendTests: XCTestCase {
    private let textProviders = ReplyProvider.allCases.filter { $0 != .codex }

    private func request(_ mode: SuggestionRequestMode = .ambientGhost) -> SuggestionRequest {
        .init(generationID: 2, app: .discord, windowTitle: "Private tab",
              ocrTranscript: "[Other] what is brunch? @sam /tmp/picture.jpg sample@example.com",
              mode: mode, userSteeringPrompt: "explain brunch", hasSpeakerLabels: true, screenshotPNGData: Data([1, 2]))
    }

    private func fixture(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("text-cli-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("offline tool")
        try Data(("#!/bin/sh\nset -eu\n" + body + "\n").utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        return tool
    }

    func testOldConfigurationAndIndependentModelsAndPaths() throws {
        var config = AutospeakConfig()
        config.codexModel = "example"
        config.inlineSpeed = .fast
        config.codexExecutablePath = "/usr/bin/true"
        let legacy = try JSONEncoder().encode(config)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("selectedCLI"))
        config = try JSONDecoder().decode(AutospeakConfig.self, from: legacy)
        XCTAssertEqual(config.provider, .codex)
        XCTAssertFalse(config.temporaryLocalReplies)
        XCTAssertFalse(config.conversation.prepareRecentReplies)
        config.temporaryLocalReplies = true
        for p in textProviders {
            config.provider = p
            XCTAssertNil(config.providerModel)
            XCTAssertNil(config.providerExecutable)
            config.providerModel = p.rawValue + "/model:7b"
            config.providerExecutable = "/mock/" + p.command
            XCTAssertTrue(p.acceptsModel(config.providerModel))
            XCTAssertEqual(p.acceptsModel(nil), !p.requiresModel)
            for invalid in ["--flag", "/absolute", "../relative", "not one", "\n", "a|b"] {
                XCTAssertFalse(p.acceptsModel(invalid))
            }
            XCTAssertFalse(config.includesDetailsImage)
        }
        var saved = try JSONDecoder().decode(AutospeakConfig.self, from: JSONEncoder().encode(config))
        XCTAssertTrue(saved.temporaryLocalReplies)
        for p in textProviders {
            saved.provider = p
            XCTAssertEqual(saved.providerModel, p.rawValue + "/model:7b")
            XCTAssertEqual(saved.providerExecutable, "/mock/" + p.command)
        }
        saved.provider = .codex
        XCTAssertEqual(saved.providerModel, "example")
        XCTAssertEqual(saved.inlineSpeed, .fast)
        XCTAssertEqual(saved.providerExecutable, "/usr/bin/true")
    }

    func testTextCommandsSendOnlySanitizedStdin() throws {
        let dir = try fixture("exit 1").deletingLastPathComponent()
        for p in textProviders {
            var config = AutospeakConfig()
            config.provider = p
            config.providerModel = "mock:1"
            let command = try TextInvocation(config: config, request: request(), directory: dir)
            if p == .ollama || p == .lmStudio {
                XCTAssertEqual(command.arguments[1], "mock:1")
            } else {
                XCTAssertEqual(command.arguments.suffix(2), ["--model", "mock:1"])
            }
            XCTAssertFalse(command.arguments.contains { $0.contains("brunch") || $0.contains("Private tab") })
            let text = String(decoding: command.input, as: UTF8.self)
            XCTAssertTrue(text.contains("what is brunch?"))
            XCTAssertFalse(text.contains("example.com"))
            XCTAssertFalse(text.contains("Private tab"))
            switch p {
            case .claude:
                XCTAssertEqual(command.arguments.prefix(3), ["--print", "--output-format", "json"])
                let i = try XCTUnwrap(command.arguments.firstIndex(of: "--tools"))
                XCTAssertEqual(command.arguments[i+1], "")
                for option in ["--no-session-persistence", "--strict-mcp-config", "--disable-slash-commands"] {
                    XCTAssertTrue(command.arguments.contains(option))
                }
                XCTAssertFalse(command.arguments.contains("--bare"))
            case .gemini:
                XCTAssertFalse(text.contains("@"))
                XCTAssertTrue(command.arguments.contains("--admin-policy"))
                let policy = try String(contentsOf: dir.appendingPathComponent("text-only.toml"), encoding: .utf8)
                XCTAssertTrue(policy.contains("decision = \"deny\""))
                XCTAssertTrue(policy.contains("toolName = \"*\""))
            case .copilot:
                XCTAssertFalse(text.contains("@"))
                for flag in ["--silent", "--stream=off", "--available-tools=ask_user", "--no-ask-user",
                             "--disable-builtin-mcps", "--deny-tool=read,write,shell,url,memory",
                             "--sync-session=off", "--no-auto-update"] {
                    XCTAssertTrue(command.arguments.contains(flag))
                }
            case .ollama:
                XCTAssertFalse(text.contains("picture.jpg"))
                XCTAssertTrue(command.arguments.contains("--hidethinking"))
            case .lmStudio: XCTAssertEqual(command.arguments.first, "chat")
            case .llm: XCTAssertTrue(command.arguments.contains("--no-log"))
            default: XCTFail()
            }
        }
    }

    func testAllAdaptersThroughActualPipesForInlineDetailsAndFollowUp() async throws {
        let cli = try fixture(#"""
        case "$1" in
          show) test "$2" = sample; exit 0 ;;
          run|chat) test "$2" = sample ;;
        esac
        body=$(cat)
        case "$body" in
          *"what is brunch?"*) ;;
          *) exit 6 ;;
        esac
        case "$body" in
          *"topicSummary"*) reply='{"suggestions":[{"text":"let’s try it","tone":"friendly"}],"topicSummary":"food","terms":[{"term":"brunch","explanation":"late breakfast"}],"answerToUserQuestion":"a meal"}' ;;
          *) reply='{"suggestions":["sure 🙂","let’s try it","did you try to sign in again?"]}' ;;
        esac
        echo 'Not authenticated. Sign in again. fixture-private-diagnostic' >&2
        escaped=$(printf %s "$reply" | sed 's/"/\\"/g')
        case "$1" in
          --output-format)
            test -s text-only.toml
            printf 'Loaded cached credentials.\n{"response":"%s","stats":{}}\n' "$escaped" ;;
          --print)
            printf '{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":"%s"}\n' "$escaped" ;;
          run) printf '\033[?25l⠋\r\033[2K\033[?25h%s\n\033[0m' "$reply" ;;
          prompt) printf '```json\r\n%s\r\n```\r\n' "$reply" ;;
          *) printf '%s\n' "$reply" ;;
        esac
        """#)
        for p in textProviders {
            var config = AutospeakConfig()
            config.provider = p
            config.providerExecutable = cli.path
            config.providerModel = "sample"
            let backend = CLIBackend(config: config)
            for mode in [SuggestionRequestMode.ambientGhost, .moreDetails, .steerOrAsk] {
                do {
                    let result = try await backend.generateSuggestions(for: request(mode))
                    XCTAssertEqual(result.suggestions.first?.text, mode == .ambientGhost ? "sure 🙂" : "let’s try it")
                    if mode == .ambientGhost {
                        XCTAssertEqual(result.suggestions.last?.text, "did you try to sign in again?", p.rawValue)
                    } else {
                        XCTAssertEqual(result.terms.first?.term, "brunch")
                    }
                } catch { XCTFail("\(p) \(mode) · \(error)") }
            }
        }
    }

    func testNestedFencedRepliesPreserveEscapesAndOptionalStopReasons() throws {
        let dir = try fixture("exit 1").deletingLastPathComponent()
        let expected = #"try the "blue" A\B sign"#
        let reply = try JSONSerialization.data(withJSONObject: ["suggestions": [expected]])
        let fenced = "```json\r\n" + String(decoding: reply, as: UTF8.self) + "\r\n```"
        var config = AutospeakConfig()
        for provider in [ReplyProvider.claude, .gemini] {
            config.provider = provider
            let command = try TextInvocation(config: config, request: request(), directory: dir)
            var object: [String: Any] = provider == .gemini ? ["response": fenced] :
                ["type": "result", "subtype": "success", "is_error": false, "result": fenced]
            for fields: [String: Any] in [[:], ["stop_reason": NSNull()], ["stop_reason": "stop_sequence"]] {
                object.merge(fields) { _, value in value }
                let bytes = try JSONSerialization.data(withJSONObject: object)
                let result = try command.parse(bytes, config: config, request: request())
                XCTAssertEqual(result.suggestions.map(\.text), [expected])
            }
        }
    }

    func testFailedOrRefusedTurnsCannotSupplySuggestions() throws {
        let dir = try fixture("exit 1").deletingLastPathComponent()
        let reply = #"{"suggestions":["must not appear"]}"#
        let claude: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "result": reply]
        let cases: [(ReplyProvider, [String: Any], CLIError)] = [
            (.claude, ["is_error": true], .failed(.claude)),
            (.claude, ["is_error": 0], .invalid),
            (.claude, ["subtype": "error_max_turns"], .failed(.claude)),
            (.claude, ["stop_reason": "refusal"], .invalid),
            (.claude, ["stop_reason": "max_tokens"], .invalid),
            (.claude, ["result": "I cannot help with this."], .invalid),
            (.claude, ["result": #"{"suggestions":[]}"#], .invalid),
            (.gemini, ["error": ["code": 1, "message": "private diagnostic"]], .failed(.gemini)),
            (.gemini, ["refusal": "private diagnostic"], .invalid),
            (.gemini, ["response": ""], .invalid)
        ]
        var config = AutospeakConfig()
        for provider in [ReplyProvider.claude, .gemini] {
            config.provider = provider
            let command = try TextInvocation(config: config, request: request(), directory: dir)
            XCTAssertFalse(command.arguments.contains("--model"))
            let success = provider == .claude ? claude : ["response": reply]
            for (p, fields, expected) in cases where p == provider {
                let data = try JSONSerialization.data(withJSONObject: success.merging(fields) { _, new in new })
                XCTAssertThrowsError(try command.parse(data, config: config, request: request())) {
                    XCTAssertEqual($0 as? CLIError, expected, "\(p), \(fields.keys)")
                }
            }
        }
    }

    func testProgressCannotHideErrorsOrTurnLogsIntoReplies() throws {
        var config = AutospeakConfig()
        config.provider = .ollama
        config.providerModel = "offline"
        let dir = try fixture("exit 1").deletingLastPathComponent()
        let command = try TextInvocation(config: config, request: request(), directory: dir)
        let json = #"{"suggestions":["private diagnostic"]}"#
        for text in ["⠋\r\u{1B}[2K", "Error: \(json)", "\(json)\nfailed", "\(json)\n\(json)",
                     #"{"suggestions":["   "]}"#, #"{"suggestions":[]}"#, #"{"error":"failed"}"#,
                     "{\"suggestions\":[\"bad\u{1B}[0moutput\"]}"] {
            XCTAssertThrowsError(try command.parse(Data(text.utf8), config: config, request: request())) {
                XCTAssertEqual($0 as? CLIError, .invalid)
            }
        }
        let answer = #"{"suggestions":[],"topicSummary":"","terms":[],"answerToUserQuestion":"a meal"}"#
        let followUp = try command.parse(Data(answer.utf8), config: config, request: request(.steerOrAsk))
        XCTAssertEqual(followUp.answerToUserQuestion, "a meal")
        XCTAssertTrue(followUp.suggestions.isEmpty)
    }

    func testBadOutputAndMissingModelNeverUseAnotherCLI() async throws {
        var config = AutospeakConfig()
        config.provider = .copilot
        let backend = CLIBackend(config: config)
        let cases: [(String, CLIError)] = [
            ("echo partial", .invalid),
            (#"echo '{"suggestions":["wrong"]}'; echo 'sensitive output' >&2; exit 7"#, .failed(.copilot)),
            ("echo '{\"suggestions\":[\"bad\"],\"unexpected\":true}'", .invalid),
            ("echo '{\"suggestions\":[\"bad\"]}'; head -c 1200000 /dev/zero", .invalid)
        ]
        for (body, expected) in cases {
            config.providerExecutable = try fixture(body).path
            backend.updateConfig(config)
            do { _ = try await backend.generateSuggestions(for: request()); XCTFail() }
            catch { XCTAssertEqual(error as? CLIError, expected) }
        }
        config.provider = .ollama
        config.providerExecutable = try fixture("if [ \"$1\" = show ]; then exit 1; fi; echo '{\"suggestions\":[\"wrong\"]}'").path
        config.providerModel = "unknown"
        backend.updateConfig(config)
        do { _ = try await backend.generateSuggestions(for: request()); XCTFail() }
        catch CLIError.missingModel {}
        config.providerModel = nil
        backend.updateConfig(config)
        do { _ = try await backend.generateSuggestions(for: request()); XCTFail() }
        catch CLIError.chooseModel(.ollama) {}
    }

    func testNonzeroAuthenticationWordsRemainGenericAndPrivate() async throws {
        for status in [1, 7, 23] {
            let cli = try fixture(#"""
            if [ "$1" = show ]; then exit 0; fi
            cat >/dev/null
            echo '{"suggestions":["fixture-private-reply: not logged in, HTTP 401"]}'
            echo 'fixture-private-diagnostic: authentication failed; sign in again' >&2
            exit
            """# + " \(status)")
            for provider in textProviders {
                var config = AutospeakConfig()
                config.provider = provider
                config.providerModel = "sample"
                config.providerExecutable = cli.path
                do {
                    _ = try await CLIBackend(config: config).generateSuggestions(for: request())
                    XCTFail("Accepted a nonzero exit status for \(provider.rawValue)")
                } catch {
                    XCTAssertEqual(error as? CLIError, .failed(provider))
                    XCTAssertEqual(error.localizedDescription, CLIError.failed(provider).localizedDescription)
                    XCTAssertFalse(error.localizedDescription.contains("fixture-private"))
                    XCTAssertFalse(String(describing: error).contains("fixture-private"))
                }
            }
        }
    }

    func testCancellationAndTimeoutDrainBothStreams() async throws {
        let cli = try fixture("echo output; echo error >&2; sleep 12")
        var cfg = AutospeakConfig()
        cfg.provider = .claude
        cfg.providerExecutable = cli.path
        let backend = CLIBackend(config: cfg)
        let task = Task { try await backend.generateSuggestions(for: request()) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        cfg.codexTimeoutSeconds = 0.1
        backend.updateConfig(cfg)
        do { _ = try await backend.generateSuggestions(for: request()); XCTFail() }
        catch CLIError.timedOut {}
    }

    func testAlreadyCancelledRequestDoesNotReportExecutableError() async throws {
        var config = AutospeakConfig()
        config.provider = .claude
        config.providerExecutable = "/missing/offline-cli"
        let backend = CLIBackend(config: config)
        do { _ = try await backend.generateSuggestions(for: request()); XCTFail("Missing CLI succeeded") }
        catch CLIError.unavailable(.claude) {}

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await backend.generateSuggestions(for: request())
        }
        do { _ = try await task.value; XCTFail("Canceled request returned suggestions") }
        catch is CancellationError {}
        catch { XCTFail("Canceled request reported \(error)") }
    }

    private struct TimedOllama: CodexProcessRunning {
        struct State {
            var now = ContinuousClock.now
            var commands = [String]()
            var timeouts = [TimeInterval]()
        }
        let state: OSAllocatedUnfairLock<State>
        let preflight: Duration
        let output: CLIOutput

        func run(executable: URL, arguments: [String], stdin: Data, directory: URL,
                 timeout: TimeInterval) async throws -> (status: Int32, stderr: String) {
            let command = try XCTUnwrap(arguments.first)
            state.withLock {
                $0.commands.append(command)
                $0.timeouts.append(timeout)
                $0.now += command == "show" ? preflight : .milliseconds(700)
            }
            // A process can report success even if draining the final bytes took too long.
            if command == "run" { output.append(Array(#"{"suggestions":["too late"]}"#.utf8)[...]) }
            return (0, "")
        }
    }

    func testOllamaPreflightAndGenerationShareRequestTimeout() async throws {
        var config = AutospeakConfig()
        config.provider = .ollama
        config.providerModel = "offline-model"
        config.providerExecutable = try fixture("exit 1").path
        config.codexTimeoutSeconds = 1
        let backend = CLIBackend(config: config)
        for preflight in [Duration.milliseconds(600), .seconds(1)] {
            let state = OSAllocatedUnfairLock(initialState: TimedOllama.State())
            do {
                _ = try await backend.generateSuggestions(for: request(), now: { state.withLock { $0.now } },
                    runner: { TimedOllama(state: state, preflight: preflight, output: $0) })
                XCTFail("Preflight and generation exceeded the request timeout")
            } catch CLIError.timedOut {}
            let result = state.withLock { $0 }
            XCTAssertEqual(result.commands, preflight < .seconds(1) ? ["show", "run"] : ["show"])
            XCTAssertEqual(result.timeouts, preflight < .seconds(1) ? [1, 0.4] : [1])
        }
    }

    func testInvalidTimeoutDoesNotLaunchPreflight() async throws {
        let cli = try fixture(#": > "$0.started""#)
        var config = AutospeakConfig()
        config.provider = .ollama
        config.providerModel = "offline-model"
        config.providerExecutable = cli.path
        for timeout in [0, -1, TimeInterval.nan, .infinity] {
            config.codexTimeoutSeconds = timeout
            do {
                _ = try await CLIBackend(config: config).generateSuggestions(for: request())
                XCTFail("Accepted invalid timeout \(timeout)")
            } catch CLIError.timedOut {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cli.path + ".started"))
    }
}
