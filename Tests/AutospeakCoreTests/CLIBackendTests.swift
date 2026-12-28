import Foundation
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
            XCTAssertTrue(command.arguments.contains("mock:1"))
            XCTAssertFalse(command.arguments.contains { $0.contains("brunch") || $0.contains("Private tab") })
            let text = String(decoding: command.input, as: UTF8.self)
            XCTAssertTrue(text.contains("what is brunch?"))
            XCTAssertFalse(text.contains("example.com"))
            XCTAssertFalse(text.contains("Private tab"))
            switch p {
            case .claude:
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
          show) test "$2" = sample && exit 0 ;;
          --output-format) test -s text-only.toml; gemini=yes ;;
          *) gemini=no ;;
        esac
        body=$(cat)
        case "$body" in
          *"what is brunch?"*) ;;
          *) exit 6 ;;
        esac
        case "$body" in
          *"topicSummary"*) reply='{"suggestions":[{"text":"let’s try it","tone":"friendly"}],"topicSummary":"food","terms":[{"term":"brunch","explanation":"late breakfast"}],"answerToUserQuestion":"a meal"}' ;;
          *) reply='{"suggestions":["sure 🙂","let’s try it"]}' ;;
        esac
        echo 'diagnostic ignored' >&2
        if [ "$gemini" = yes ]; then
          printf '{"response":"%s","stats":{}}\n' "$(printf %s "$reply" | sed 's/"/\\"/g')"
        elif [ "$1" = prompt ]; then
          printf '```json\n%s\n```\n' "$reply"
        else
          printf '%s\n' "$reply"
        fi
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
                    if mode != .ambientGhost { XCTAssertEqual(result.terms.first?.term, "brunch") }
                } catch { XCTFail("\(p) \(mode) · \(error)") }
            }
        }
    }

    func testBadOutputAndMissingModelNeverUseAnotherCLI() async throws {
        var config = AutospeakConfig()
        config.provider = .claude
        let backend = CLIBackend(config: config)
        let cases: [(String, CLIError)] = [
            ("echo partial", .invalid),
            ("echo 'sensitive output' >&2; exit 7", .failed(.claude)),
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

    func testOllamaPreflightAndGenerationShareRequestTimeout() async throws {
        let cli = try fixture(#"""
        if [ "$1" = show ]; then
          sleep 0.6
          exit 0
        fi
        test "$1" = run
        : > "$0.started"
        sleep 0.7
        : > "$0.finished"
        printf '%s\n' '{"suggestions":["too late"]}'
        """#)
        var config = AutospeakConfig()
        config.provider = .ollama
        config.providerModel = "offline-model"
        config.providerExecutable = cli.path
        config.codexTimeoutSeconds = 1
        do {
            _ = try await CLIBackend(config: config).generateSuggestions(for: request())
            XCTFail("Preflight and generation exceeded the request timeout")
        } catch CLIError.timedOut {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: cli.path + ".started"), "Preflight must succeed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cli.path + ".finished"), "Generation got a fresh timeout")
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
