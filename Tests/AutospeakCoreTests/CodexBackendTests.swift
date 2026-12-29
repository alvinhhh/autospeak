import Darwin
import Foundation
import XCTest
@testable import AutospeakCore

private struct FixtureRunner: CodexProcessRunning {
    let action: @Sendable ([String], Data, URL) throws -> (Int32, String)
    func run(executable: URL, arguments: [String], stdin: Data, directory: URL, timeout: TimeInterval) async throws -> (status: Int32, stderr: String) {
        try action(arguments, stdin, directory)
    }
}

@MainActor
final class CodexBackendTests: XCTestCase {
    private let config = AutospeakConfig(attachScreenshotForDetails: true, codexExecutablePath: "/usr/bin/true")
    private let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
    private func request(_ image: Data? = nil, mode: SuggestionRequestMode = .moreDetails) -> SuggestionRequest {
        SuggestionRequest(generationID: 1, app: .discord, windowTitle: "", ocrTranscript: "nerfed secret", mode: mode, userSteeringPrompt: "what is nerfed?", screenshotPNGData: image)
    }

    private func inlineTool(_ body: String, timeout: TimeInterval = 5) throws -> (CodexBackend, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let tool = root.appendingPathComponent("mock-codex")
        let script = #"""
        #!/bin/sh
        set -eu
        start() { printf '%s\n' '{"type":"turn.started"}'; }
        item() { printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"{\"suggestions\":[\"inline\"]}"}}'; }
        done_event() { printf '%s\n' '{"type":"turn.completed"}'; }
        reply() { start; item; done_event; }
        \#(body)
        """#
        try Data((script + "\n").utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        var settings = config
        settings.codexExecutablePath = tool.path
        settings.codexTimeoutSeconds = timeout
        return (CodexBackend(config: settings, tempRoot: root), root)
    }

    func testInlineOnlyFallsBackToFileWhenToolEmitsNoEvents() async throws {
        let file = #"printf '%s\n' '{"suggestions":["file"]}' > out.json"# + "\n"
        let (fileOnly, _) = try inlineTool(file + "echo diagnostic >&2")
        let result = try await fileOnly.generateSuggestions(for: request(mode: .ambientGhost))
        XCTAssertEqual(result.suggestions.map(\.text), ["file"])

        for events in [
            #"start; item; printf '%s\n' '{"type":"turn.failed"}'"#,
            "start; item; item; done_event",
            "start; printf '%262145s\\n' x; item; done_event",
            "start; item",
            #"start; printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"invalid"}}'; done_event"#
        ] {
            let (backend, _) = try inlineTool(file + events)
            do {
                _ = try await backend.generateSuggestions(for: request(mode: .ambientGhost))
                XCTFail("File masked rejected events: \(events)")
            } catch AutospeakError.invalidModelResponse {}
        }
    }

    func testExpiredTurnCannotPublishDuringDrainOrFallBackToFile() {
        let start = #"{"type":"turn.started"}"# + "\n"
        let item = #"{"type":"item.completed","item":{"type":"agent_message","text":"{\"suggestions\":[\"inline\"]}"}}"# + "\n"
        let done = #"{"type":"turn.completed"}"# + "\n"
        var expired = CodexTurnEvents(deadline: .now - .seconds(1))
        XCTAssertNil(expired.append(Array((start + item).utf8)[...]))
        XCTAssertNil(expired.append(Array(done.utf8)[...]))
        XCTAssertFalse(expired.isEmpty)
        var live = CodexTurnEvents(deadline: .now + .seconds(60))
        XCTAssertEqual(live.append(Array((start + item + done).utf8)[...]), Data(#"{"suggestions":["inline"]}"#.utf8))
    }

    func testInlineTimeoutCleansUpEvenIfTheToolRepliesOnTermination() async throws {
        let (backend, root) = try inlineTool(#"""
        trap 'reply; exit 0' TERM
        while :; do /bin/sleep 5 || :; done
        """#, timeout: 0.5)
        do {
            _ = try await backend.generateSuggestions(for: request(mode: .ambientGhost))
            XCTFail("Published a response during timeout cleanup")
        } catch AutospeakError.codexTimedOut {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["mock-codex"])
    }

    func testExpiredRequestDoesNotLaunchTool() async throws {
        let (backend, root) = try inlineTool(": > ../launched; reply", timeout: .leastNonzeroMagnitude)
        do {
            _ = try await backend.generateSuggestions(for: request(mode: .ambientGhost))
            XCTFail("Expired request succeeded")
        } catch AutospeakError.codexTimedOut {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("launched").path))
    }

    func testInlineCancellationWaitsForReapingAndDirectoryCleanup() async throws {
        let (backend, root) = try inlineTool("trap '' TERM; echo $$ > ../pid; exec /bin/sleep 10")
        let pidFile = root.appendingPathComponent("pid")
        let input = request(mode: .ambientGhost)
        let task = Task { try await backend.generateSuggestions(for: input) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(2)
        var child: Int32?
        while child == nil && .now < deadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8) {
                child = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if child == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let pid = try XCTUnwrap(child)
        XCTAssertGreaterThan(pid, 0)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertNotEqual(kill(pid, 0), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["mock-codex", "pid"])
    }

    func testInlineSuccessReturnsBeforeToolExits() async throws {
        let (backend, root) = try inlineTool(#"""
        reply
        while [ ! -e ../release ]; do /bin/sleep 0.02; done
        """#)
        let result = try await backend.generateSuggestions(for: request(mode: .ambientGhost))
        XCTAssertEqual(result.suggestions.map(\.text), ["inline"])
        try Data().write(to: root.appendingPathComponent("release"))
        let deadline = ContinuousClock.now + .seconds(2)
        while try FileManager.default.contentsOfDirectory(atPath: root.path).count > 2 && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["mock-codex", "release"])
    }

    func testSpeedIsOptInPerModelAndOnlyForInlineReplies() async throws {
        var preferences = config
        let saved = try JSONEncoder().encode(preferences)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("inlineSpeeds"))
        XCTAssertEqual(try JSONDecoder().decode(AutospeakConfig.self, from: saved).inlineSpeed, .standard)
        preferences.codexModel = "first-model"
        preferences.inlineSpeed = .fast
        preferences.codexModel = "second-model"
        XCTAssertEqual(preferences.inlineSpeed, .standard)
        preferences.inlineSpeed = .ultrafast
        preferences = try JSONDecoder().decode(AutospeakConfig.self, from: JSONEncoder().encode(preferences))
        for (name, speed) in [("second-model", CodexSpeed.ultrafast), ("first-model", .fast), ("third-model", .standard)] {
            preferences.codexModel = name
            XCTAssertEqual(preferences.inlineSpeed, speed)
            for mode: SuggestionRequestMode in [.ambientGhost, .moreDetails, .steerOrAsk] {
                let runner = FixtureRunner { args, stdin, dir in
                    let inline = mode == .ambientGhost
                    let selected = args.filter { $0.hasPrefix("service_tier=") }
                    XCTAssertEqual(selected, inline && speed != .standard ? ["service_tier=\"\(speed.rawValue)\""] : [])
                    XCTAssertEqual(args.contains(#"model_instructions_file="inline.txt""#), inline)
                    if inline {
                        let url = dir.appendingPathComponent("inline.txt")
                        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
                        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("nerfed secret"))
                    }
                    XCTAssertTrue(String(decoding: stdin, as: UTF8.self).contains("nerfed secret"))
                    let output = inline ? #"{"suggestions":["hey\nthere","a","b"]}"# :
                        #"{"suggestions":[{"text":"hi","tone":"warm"}],"terms":[],"topicSummary":"","answerToUserQuestion":null}"#
                    try Data(output.utf8).write(to: dir.appendingPathComponent("out.json"))
                    return (0, "")
                }
                let result = try await CodexBackend(config: preferences, runner: runner).generateSuggestions(for: request(mode: mode))
                XCTAssertEqual(result.suggestions.first?.text, mode == .ambientGhost ? "hey there" : "hi")
            }
        }
        preferences.codexModel = "first-model"
        preferences.inlineSpeed = .standard
        preferences.codexModel = "second-model"
        XCTAssertEqual(preferences.inlineSpeed, .ultrafast)
    }

    func testOnlyOneSuccessfulCompleteJSONTurnCanBeDisplayed() throws {
        let start = #"{"type":"turn.started"}"# + "\n"
        let item = #"{"type":"item.completed","item":{"type":"agent_message","text":"{\"suggestions\":[\"hi 🎈\"]}"}}"# + "\n"
        let done = #"{"type":"turn.completed"}"# + "\n"
        var reader = CodexTurnEvents()
        for byte in (start + item + String(done.dropLast())).utf8 {
            XCTAssertNil(reader.append([byte][...]))
        }
        let bytes = try XCTUnwrap(reader.append([10][...]))
        XCTAssertNil(reader.append(Array((start + item + done).utf8)[...]))
        let decoded = try CodexBackend.validatedResponse(bytes, request: request(mode: .ambientGhost), config: config)
        XCTAssertEqual(decoded.suggestions.map(\.text), ["hi 🎈"])
        XCTAssertThrowsError(try CodexBackend.validatedResponse(bytes, request: request(), config: config))
        let rejected = [done, item + done, start + item + item + done,
                        start + item + "{\"type\":\"turn.failed\"}\n" + done,
                        start + "{\"type\":\"item.started\",\"item\":{\"type\":\"command_execution\"}}\n" + item + done,
                        start + "not an event\n" + item + done, start + String(repeating: " ", count: 262_145) + item + done]
        for stream in rejected {
            var reader = CodexTurnEvents()
            XCTAssertNil(reader.append(Array(stream.utf8)[...]))
        }
        for bad in [#"{"suggestions":[]}"#, #"{"suggestions":["a",0]}"#, #"{"suggestions":["hello"],"extra":true}"#] {
            XCTAssertThrowsError(try CodexBackend.validatedResponse(Data(bad.utf8), request: request(mode: .ambientGhost), config: config))
        }
    }

    func testEventReaderDeliversBeforeChildExitAndLeavesStderrSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let receipt = root.appendingPathComponent("ack")
        let runner = FoundationCodexProcessRunner { data in try? data.write(to: receipt) }
        let script = #"""
        echo '{"type":"turn.failed"}' >&2
        echo '{"type":"turn.started"}'
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"ok"}}'
        echo '{"type":"turn.completed"}'
        while [ ! -e ack ]; do /bin/sleep 0.02; done
        """#
        let exit = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                        stdin: Data(), directory: root, timeout: 3)
        XCTAssertEqual(exit.status, 0)
        XCTAssertTrue(exit.stderr.contains("turn.failed"))
        XCTAssertEqual(try Data(contentsOf: receipt), Data("ok".utf8))
    }

    func testChosenModelIsPassedAsOneArgumentAndInvalidIDDoesNotRun() async throws {
        var preferences = config
        preferences.codexModel = "example/fast-v2"
        let backend = CodexBackend(config: preferences, runner: FixtureRunner { args, _, dir in
            XCTAssertEqual(args.suffix(3), ["-m", "example/fast-v2", "-"])
            try #"{"suggestions":[{"text":"later","tone":"casual"}],"topicSummary":"","terms":[],"answerToUserQuestion":null}"#
                .write(to: dir.appendingPathComponent("out.json"), atomically: false, encoding: .utf8)
            return (0, "")
        })
        let response = try await backend.generateSuggestions(for: request(mode: .ambientGhost))
        XCTAssertEqual(response.suggestions.first?.text, "later")
        preferences.codexModel = "--other-option"
        let invalid = CodexBackend(config: preferences, runner: FixtureRunner { _, _, _ in
            XCTFail("Must reject an invalid model before launch")
            return (1, "")
        })
        do {
            _ = try await invalid.generateSuggestions(for: request())
            XCTFail("Invalid model ID accepted")
        } catch AutospeakError.codexFailed { }
    }

    func testInvocationAndCleanup() async throws {
        let isolatedRoot = FileManager.default.temporaryDirectory.appendingPathComponent("autospeak-testroot-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: isolatedRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: isolatedRoot) }

        for success in [true, false] {
            let receipt = isolatedRoot.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: receipt) }
            let backend = CodexBackend(config: config, runner: FixtureRunner { args, stdin, dir in
                try dir.path.write(to: receipt, atomically: true, encoding: .utf8)
                let schema = dir.appendingPathComponent("schema.json"), output = dir.appendingPathComponent("out.json"), image = dir.appendingPathComponent("context.png")
                XCTAssertEqual(args, [
                    "exec", "--ephemeral", "--ignore-user-config", "--ignore-rules",
                    "--disable", "shell_tool", "--disable", "apps", "--disable", "browser_use", "--disable", "computer_use", "--disable", "sleep_tool",
                    "-c", "features.plugins=false", "-c", "features.remote_plugin=false", "-c", "features.memories=false",
                    "-c", "features.multi_agent=false", "-c", "features.hooks=false", "-c", "features.shell_snapshot=false",
                    "-c", "features.image_generation=false", "-c", "features.chronicle=false", "-c", "features.sqlite=false",
                    "-c", #"history.persistence="none""#,
                    "-c", #"web_search="disabled""#,
                    "-s", "read-only", "--skip-git-repo-check", "-C", dir.path,
                    "-c", #"model_reasoning_effort="low""#,
                    "--output-schema", schema.path, "-o", output.path, "--color", "never",
                    "-i", image.path, "-"
                ])
                XCTAssertTrue(String(decoding: stdin, as: UTF8.self).contains("nerfed secret"))
                for (url, mode) in [(dir, 0o700), (schema, 0o600), (image, 0o600), (output, 0o600)] {
                    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, mode)
                }
                // Create nested diagnostic subdirectory to verify recursive descriptor-safe cleanup removes it!
                let nested = dir.appendingPathComponent("diag/sub")
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try Data("trace".utf8).write(to: nested.appendingPathComponent("log.txt"))

                func inspect(_ object: [String: Any]) throws {
                    if let props = object["properties"] as? [String: [String: Any]] {
                        XCTAssertEqual(object["additionalProperties"] as? Bool, false)
                        XCTAssertEqual(Set(try XCTUnwrap(object["required"] as? [String])), Set(props.keys))
                        for value in props.values { try inspect(value) }
                    }
                    if let items = object["items"] as? [String: Any] { try inspect(items) }
                }
                try inspect(XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: schema)) as? [String: Any]))
                try #"{"suggestions":[{"text":"hi\nthere","tone":"friendly"}],"topicSummary":"","terms":[],"answerToUserQuestion":null}"#.write(to: output, atomically: false, encoding: .utf8)
                return success ? (0, "") : (1, "please login")
            }, tempRoot: isolatedRoot)
            do {
                let bundle = try await backend.generateSuggestions(for: request(png))
                XCTAssertTrue(success)
                XCTAssertEqual(bundle.suggestions.first?.text, "hi there")
            } catch AutospeakError.codexNotAuthenticated { XCTAssertFalse(success) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: try String(contentsOf: receipt, encoding: .utf8)))
        }
    }

    func testRejectedInputsAndHopByHopAncestorTrustValidation() async throws {
        let runner = FixtureRunner { _, _, _ in XCTFail("Unexpected invocation"); return (1, "") }
        for path in ["relative", "/etc/hosts", "/usr/bin/true;echo", "/does/not/exist"] {
            XCTAssertThrowsError(try CodexBackend(config: .init(codexExecutablePath: path)).resolveAndValidateExecutablePath())
        }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("autospeak-gw-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gwFile = tempDir.appendingPathComponent("fake-codex")
        FileManager.default.createFile(atPath: gwFile.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o775])
        XCTAssertNil(CodexBackend.isTrustedExecutablePath(gwFile.path))

        // Intermediate symlink hop inside a group-writable directory MUST be rejected even if outer & final paths are clean!
        let gwHopDir = tempDir.appendingPathComponent("gw-hop")
        try FileManager.default.createDirectory(at: gwHopDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o770])
        let hopLink = gwHopDir.appendingPathComponent("hop-link")
        try FileManager.default.createSymbolicLink(atPath: hopLink.path, withDestinationPath: "/usr/bin/true")
        let cleanDir = tempDir.appendingPathComponent("clean")
        try FileManager.default.createDirectory(at: cleanDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let outerLink = cleanDir.appendingPathComponent("entry")
        try FileManager.default.createSymbolicLink(atPath: outerLink.path, withDestinationPath: hopLink.path)
        XCTAssertNil(CodexBackend.isTrustedExecutablePath(outerLink.path))

        let codexLeaf = gwHopDir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: codexLeaf, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        XCTAssertNil(FoundationCodexProcessRunner.resolveTrustedOwnedDirectory(codexLeaf.path))

        for image in [Data([0]), png + Data(count: 8 * 1024 * 1024)] {
            do { _ = try await CodexBackend(config: config, runner: runner).generateSuggestions(for: request(image)); XCTFail() }
            catch AutospeakError.privacyBlocked {}
        }
        var invalid = config
        invalid.codexModel = "--dangerously-bypass"
        do { _ = try await CodexBackend(config: invalid, runner: runner).generateSuggestions(for: request()); XCTFail() }
        catch AutospeakError.codexFailed {}
    }

    func testCancellationEscalatesOnceWhenATurnIgnoresTermination() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ready = directory.appendingPathComponent("ready")
        let runner = FoundationCodexProcessRunner { _ in XCTFail("No result expected") }
        let task = Task {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                 arguments: ["-c", "trap '' TERM; echo $$ > ready; exec /bin/sleep 8"],
                                 stdin: Data(), directory: directory, timeout: 5)
        }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(2)
        var child: Int32?
        while child == nil && .now < deadline {
            if let text = try? String(contentsOf: ready, encoding: .utf8) {
                child = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if child == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let pid = try XCTUnwrap(child)
        XCTAssertGreaterThan(pid, 0)
        let start = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertNotEqual(kill(pid, 0), 0)
    }

    func testRealRunnerTimeoutCancellationAndDeterministicDescendantReaping() async throws {
        let runner = FoundationCodexProcessRunner()
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("autospeak-runtest-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workDir) }

        func sleep(_ timeout: TimeInterval) async throws {
            _ = try await runner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["20"], stdin: Data(), directory: workDir, timeout: timeout)
        }
        let started = ContinuousClock.now
        do { try await sleep(0.05); XCTFail() } catch AutospeakError.codexTimedOut {}
        let task = Task { try await sleep(10) }
        try await Task.sleep(for: .milliseconds(40))
        task.cancel()
        do { try await task.value; XCTFail() } catch is CancellationError {}
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))

        // Deterministic readiness handshake: require valid child PID before cancelling and verify disappearance within bounded wait.
        let pidFile = workDir.appendingPathComponent("child.pid")
        let tmpPidFile = workDir.appendingPathComponent("child.pid.tmp")
        let script = "/bin/sleep 20 & echo $! > '\(tmpPidFile.path)' && mv '\(tmpPidFile.path)' '\(pidFile.path)'; wait"
        let groupTask = Task {
            _ = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], stdin: Data(), directory: workDir, timeout: 10)
        }
        var childPid: Int32 = 0
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < readyDeadline {
            if let raw = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int32(raw), parsed > 0 {
                childPid = parsed
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertGreaterThan(childPid, 0, "Child PID handshake failed — test did not verify descendant reaping!")
        groupTask.cancel()
        do { try await groupTask.value; XCTFail() } catch is CancellationError {}

        var died = false
        let deathDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deathDeadline {
            if kill(childPid, 0) != 0 {
                died = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(died, "Descendant process \(childPid) survived process-group cancellation!")
    }

    func testStaleTempDirectoryReapingRespectsActiveLockHardLinksAndNestedDirs() throws {
        let isolatedRoot = FileManager.default.temporaryDirectory.appendingPathComponent("autospeak-reaproot-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: isolatedRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: isolatedRoot) }

        // 1. Unlocked stale directory (with valid UUID name, `.lock` file, nested dir, and hard-linked file) IS reaped cleanly without overwriting external file!
        let externalFile = isolatedRoot.appendingPathComponent("preserved.txt")
        try Data("keep-me-intact".utf8).write(to: externalFile)
        let stale = isolatedRoot.appendingPathComponent("autospeak-req-" + UUID().uuidString)
        XCTAssertEqual(mkdir(stale.path, 0o700), 0)
        let staleLock = stale.appendingPathComponent(".lock").path
        let staleLockFD = open(staleLock, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(staleLockFD, 0)
        close(staleLockFD)
        let nestedDir = stale.appendingPathComponent("nested")
        XCTAssertEqual(mkdir(nestedDir.path, 0o700), 0)
        try Data("nested-data".utf8).write(to: nestedDir.appendingPathComponent("child.txt"))
        let linked = stale.appendingPathComponent("out.json")
        XCTAssertEqual(link(externalFile.path, linked.path), 0)

        // 2. Actively locked directory MUST NOT be deleted by reaper!
        let active = isolatedRoot.appendingPathComponent("autospeak-req-" + UUID().uuidString)
        XCTAssertEqual(mkdir(active.path, 0o700), 0)
        let lockPath = active.appendingPathComponent(".lock").path
        let lockFD = open(lockPath, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        defer { if lockFD >= 0 { close(lockFD) } }
        XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)

        // 3. Directory with prefix but invalid non-UUID suffix MUST be untouched!
        let nonUUID = isolatedRoot.appendingPathComponent("autospeak-req-not-a-uuid")
        XCTAssertEqual(mkdir(nonUUID.path, 0o700), 0)

        CodexBackend.reapStaleTempDirectories(in: isolatedRoot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertEqual(try String(contentsOf: externalFile, encoding: .utf8), "keep-me-intact")
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nonUUID.path))
    }

    func testMalformedOutput() async throws {
        let runner = FixtureRunner { _, _, dir in
            try #"{"suggestions":[],"topicSummary":"","terms":[]}"#.write(to: dir.appendingPathComponent("out.json"), atomically: false, encoding: .utf8)
            return (0, "")
        }
        do { _ = try await CodexBackend(config: config, runner: runner).generateSuggestions(for: request()); XCTFail() }
        catch AutospeakError.invalidModelResponse {}
    }

    func testInlineSchemaHasOnlyRepliesAndKeepsToneWithStrictDecoding() async throws {
        let runner = FixtureRunner { _, _, dir in
            let schema = try Data(contentsOf: dir.appendingPathComponent("schema.json"))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: schema) as? [String: Any])
            XCTAssertEqual(object["required"] as? [String], ["suggestions"])
            XCTAssertEqual(object["additionalProperties"] as? Bool, false)
            try #"{"suggestions":[{"text":"hi","tone":"casual"}]}"#
                .write(to: dir.appendingPathComponent("out.json"), atomically: false, encoding: .utf8)
            return (0, "")
        }
        let result = try await CodexBackend(config: config, runner: runner).generateSuggestions(for: request(mode: .ambientGhost))
        XCTAssertEqual(result.suggestions.first?.tone, "casual")
        XCTAssertEqual(result.suggestions.first?.text, "hi")
        XCTAssertTrue(result.terms.isEmpty)
        for output in [#"{"suggestions":[{"text":"hi"}]}"#, #"{"suggestions":[{"text":"hi","tone":"t","sender":"a"}]}"#,
                       #"{"suggestions":[]}"#, #"{"suggestions":[{"text":"hi","tone":null}]}"#] {
            let invalid = FixtureRunner { _, _, dir in
                try output.write(to: dir.appendingPathComponent("out.json"), atomically: false, encoding: .utf8)
                return (0, "")
            }
            do {
                _ = try await CodexBackend(config: config, runner: invalid).generateSuggestions(for: request(mode: .ambientGhost))
                XCTFail("Unexpected inline output accepted")
            } catch AutospeakError.invalidModelResponse {}
        }
    }

    func testRunnerDeliversExactInputAcrossPipeAndLargeFallback() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autospeak-input-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        for size in [0, 1, 5_000, 96_000] {
            let input = Data(String(repeating: "é", count: size).utf8)
            let result = try await FoundationCodexProcessRunner().run(
                executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "/usr/bin/wc -c >&2"],
                stdin: input, directory: folder, timeout: 5)
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(Int(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)), input.count)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    func testMockModes() async throws {
        let mock = MockSuggestionBackend()
        for (mode, count) in [(SuggestionRequestMode.ambientGhost, 3), (.moreDetails, 5), (.steerOrAsk, 4)] {
            let result = try await mock.generateSuggestions(for: request(mode: mode))
            XCTAssertEqual(result.suggestions.count, count)
            XCTAssertEqual(result.terms.first?.term, "nerfed")
            XCTAssertEqual(result.answerToUserQuestion != nil, mode == .steerOrAsk)
        }
    }
}
