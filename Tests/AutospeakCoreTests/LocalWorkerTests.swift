import Darwin
import Foundation
import os
import XCTest
@testable import AutospeakCore

@MainActor final class LocalWorkerTests: XCTestCase {
    private let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
        ocrTranscript: "[Other] What should I draw?", contextCharacterLimit: 512,
        mode: .ambientGhost, hasSpeakerLabels: true)

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LocalModelFailure.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private final class WorkerGate: Sendable {
        private let release = DispatchSemaphore(value: 0)
        private let state = OSAllocatedUnfairLock(initialState: (entered: false, timedOut: false))

        var entered: Bool { state.withLock { $0.entered } }
        var timedOut: Bool { state.withLock { $0.timedOut } }

        func wait() -> Bool {
            state.withLock { $0.entered = true }
            let opened = release.wait(timeout: .now() + .seconds(20)) == .success
            state.withLock { $0.timedOut = !opened }
            return opened
        }

        func open() { release.signal() }
    }

    func testUnloadInvalidatesActiveReplyEvenIfReenabledImmediately() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let launches = OSAllocatedUnfairLock(initialState: 0)
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config) {
            let first = launches.withLock { count in count += 1; return count == 1 }
            let script = first ? #"""
                printf '\006'
                read -r id line || exit 1
                : > "$1"
                read -r cancel || exit 2
                printf '%s\t["old reply"]\n' "$id"
                """# : #"""
                printf '\006'
                read -r id line || exit 1
                printf '%s\t["new reply"]\n' "$id"
                """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script, "fixture", marker.path], timeout: .seconds(5), waitsForReady: true)
        }
        defer { backend.unload() }
        backend.prewarm()
        let pending = Task { try await backend.generateSuggestions(for: request) }
        defer { pending.cancel() }
        try await waitFor { FileManager.default.fileExists(atPath: marker.path) }
        config.usesLocalModel = false
        backend.updateConfig(config)
        config.usesLocalModel = true
        backend.updateConfig(config)
        do { _ = try await pending.value; XCTFail("Accepted an invalidated reply") } catch is CancellationError {}
        let fresh = try await backend.generateSuggestions(for: request)
        XCTAssertEqual(fresh.suggestions.map(\.text), ["new reply"])
        XCTAssertEqual(launches.withLock { $0 }, 2)
    }

    func testCancelledPartialWriteDiscardsWorker() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let cancellation = PipeWakeup()
        let pending = Task.detached {
            let script = #"""
                dd bs=1 count=1 >/dev/null 2>&1 || exit 1
                : > "$1"
                exec sleep 8
                """#
            let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script, "fixture", marker.path], timeout: .seconds(5))
            let frame = Data(repeating: 32, count: 1_000_000) + Data("[]\n".utf8)
            do { _ = try worker.exchange(frame, cancellation: cancellation); return false }
            catch is CancellationError { return !worker.isRunning }
        }
        defer { cancellation.signal() }
        try await waitFor { FileManager.default.fileExists(atPath: marker.path) }
        cancellation.signal()
        let discarded = try await pending.value
        XCTAssertTrue(discarded)
    }

    func testUnloadStopsAnIdleWorkerAfterASuccessfulReply() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config) {
            let script = #"""
                echo "$$" > "$1"
                while read -r id line; do printf '%s\t["a quiet lake"]\n' "$id"; done
                """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script, "fixture", marker.path], timeout: .seconds(5))
        }
        defer { backend.unload() }
        let reply = try await backend.generateSuggestions(for: request)
        XCTAssertEqual(reply.suggestions.first?.text, "a quiet lake")
        let pid = try XCTUnwrap(pid_t(try String(contentsOf: marker, encoding: .utf8).dropLast()))
        XCTAssertGreaterThan(pid, 0)
        XCTAssertEqual(kill(pid, 0), 0)
        backend.unload()
        try await waitFor { kill(pid, 0) == -1 && errno == ESRCH }
    }

    func testUnloadStopsStalledHelperAndDescendantHoldingOutputOpen() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config) {
            let script = #"""
                read -r line || exit 1
                trap '' TERM
                sleep 10 &
                echo "$$ $!" > "$1"
                wait
                """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script, "fixture", marker.path], timeout: .seconds(6))
        }
        let pending = Task { try await backend.generateSuggestions(for: request) }
        defer { pending.cancel(); backend.unload() }
        var pids: [pid_t] = []
        try await waitFor {
            guard let line = try? String(contentsOf: marker, encoding: .utf8), line.hasSuffix("\n") else { return false }
            pids = line.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
            return pids.count == 2
        }
        backend.unload()
        try await waitFor { pids.allSatisfy { kill($0, 0) == -1 && errno == ESRCH } }
        do { _ = try await pending.value; XCTFail("Stalled exchange succeeded") } catch is CancellationError {}
    }

    func testLeaderExitClosesDescendantsPipeWithoutWaitingForTimeout() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = #"""
            read -r line || exit 1
            sleep 10 &
            echo "$!" > "$1"
            exit 1
            """#
        let pending = Task.detached {
            let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script, "fixture", marker.path], timeout: .seconds(6))
            do { _ = try worker.exchange(Data("[]\n".utf8)); return false }
            catch LocalModelFailure.inference { return true }
        }
        try await waitFor {
            guard let line = try? String(contentsOf: marker, encoding: .utf8), line.hasSuffix("\n"),
                  let pid = pid_t(line.dropLast()) else { return false }
            return kill(pid, 0) == -1 && errno == ESRCH
        }
        let sawEOF = try await pending.value
        XCTAssertTrue(sawEOF)
    }

    func testUnexpectedBufferedLineCannotBecomeNextReply() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let release = marker.appendingPathExtension("release")
        defer {
            try? FileManager.default.removeItem(at: marker)
            try? FileManager.default.removeItem(at: release)
        }
        let script = #"""
            read -r id line || exit 1
            printf '%s\t["first"]\n' "$id"
            while test ! -e "$2"; do sleep 0.01; done
            printf '%s\t["stale"]\n' "$id"
            : > "$1"
            read -r line
            """#
        let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "fixture", marker.path, release.path], timeout: .seconds(3))
        let frame = Data("[]\n".utf8)
        XCTAssertEqual(try worker.exchange(frame), ["first"])
        try Data().write(to: release)
        try await waitFor { FileManager.default.fileExists(atPath: marker.path) }
        XCTAssertThrowsError(try worker.exchange(frame))
        XCTAssertFalse(worker.isRunning)
    }

    func testDelayedDuplicateAfterSecondWriteDiscardsWorker() throws {
        let script = #"""
            printf '\006'
            read -r first line || exit 1
            printf '%s\t["first"]\n' "$first"
            read -r second line || exit 2
            printf '%s\t["first"]\n' "$first"
            read -r line
            """#
        let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script], timeout: .seconds(5), waitsForReady: true)
        XCTAssertEqual(try worker.exchange(Data("[\"chat A\"]\n".utf8)), ["first"])
        XCTAssertThrowsError(try worker.exchange(Data("[\"chat B\"]\n".utf8))) { error in
            guard case LocalModelFailure.inference = error else { return XCTFail("Unexpected error \(error)") }
        }
        XCTAssertFalse(worker.isRunning)
    }

    func testCancelledTurnStillValidatesReplyID() throws {
        let script = #"""
            read -r id line || exit 1
            read -r cancel || exit 2
            test -z "$cancel" || exit 3
            printf '%s0\t[]\n' "$id"
            read -r line
            """#
        let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script], timeout: .seconds(5)) { wakeup, stream, deadline, observing in
            // Cancel on the first read, after the full request has been sent.
            if stream.events == Int16(POLLIN), observing { wakeup.signal() }
            return wakeup.wait(&stream, until: deadline, observing: observing)
        }
        XCTAssertThrowsError(try worker.exchange(Data("[]\n".utf8))) { error in
            guard case LocalModelFailure.inference = error else { return XCTFail("Unexpected error \(error)") }
        }
        XCTAssertFalse(worker.isRunning)
    }

    func testQueuedCancellationCompletesBeforeActiveRequestIsReleased() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let release = marker.appendingPathExtension("release")
        defer {
            try? FileManager.default.removeItem(at: marker)
            try? FileManager.default.removeItem(at: release)
        }
        let enqueued = OSAllocatedUnfairLock(initialState: 0)
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config, onEnqueue: { enqueued.withLock { $0 += 1 } }) {
            let script = #"""
                printf '\006'
                read -r id line || exit 1
                : > "$1"
                while test ! -e "$2"; do sleep 0.01; done
                printf '%s\t["first reply"]\n' "$id"
                read -r id line || exit 2
                printf '%s\t["next reply"]\n' "$id"
                """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script, "fixture", marker.path, release.path],
                timeout: .seconds(20), waitsForReady: true)
        }
        let first = Task { try await backend.generateSuggestions(for: request) }
        defer { first.cancel(); backend.unload() }
        try await waitFor { FileManager.default.fileExists(atPath: marker.path) }
        var finished = false
        let queued = Task {
            defer { finished = true }
            return try await backend.generateSuggestions(for: request)
        }
        defer { queued.cancel() }
        try await waitFor { enqueued.withLock { $0 } == 2 }
        queued.cancel()
        try await waitFor { finished }
        do { _ = try await queued.value; XCTFail("Accepted a cancelled request") } catch is CancellationError {}
        try Data().write(to: release)
        let initial = try await first.value
        XCTAssertEqual(initial.suggestions.map(\.text), ["first reply"])
        let next = try await backend.generateSuggestions(for: request)
        XCTAssertEqual(next.suggestions.map(\.text), ["next reply"])
    }

    func testActiveCancellationCompletesBeforeDrainAndKeepsSuccessorReplyIsolated() async throws {
        try await verifySuccessorAfterCancellation(wrongTag: false)
    }

    func testMismatchedTagOnCancelledReplyForcesFreshWorkerForSuccessor() async throws {
        try await verifySuccessorAfterCancellation(wrongTag: true)
    }

    private func verifySuccessorAfterCancellation(wrongTag: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let active = directory.appendingPathComponent("active")
        let replied = directory.appendingPathComponent("replied")
        let successor = directory.appendingPathComponent("successor")
        let drain = WorkerGate()
        defer { drain.open() }
        let enqueued = OSAllocatedUnfairLock(initialState: 0)
        let launches = OSAllocatedUnfairLock(initialState: 0)
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config, onEnqueue: { enqueued.withLock { $0 += 1 } }) {
            let firstLaunch = launches.withLock { count in count += 1; return count == 1 }
            let script = firstLaunch ? #"""
                read -r first line || exit 1
                : > "$1"
                read -r cancel || exit 2
                test -z "$cancel" || exit 3
                printf '%s%s\t["cancelled reply"]\n' "$first" "$4"
                : > "$2"
                """# : ""
            let respond = #"""
                read -r next line || exit 4
                : > "$3"
                printf '%s\t["successor reply"]\n' "$next"
                read -r line
                """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script + "\n" + respond, "fixture", active.path, replied.path, successor.path,
                            wrongTag ? "0" : ""],
                timeout: .seconds(20)) { wakeup, stream, deadline, observing in
                    if stream.events == Int16(POLLIN), !observing, !drain.entered {
                        guard drain.wait() else { errno = ETIMEDOUT; return -1 }
                        // The reply marker establishes that data is buffered. Pausing
                        // here must not spend the helper's normal drain deadline.
                        return poll(&stream, 1, 0)
                    }
                    return wakeup.wait(&stream, until: deadline, observing: observing)
                }
        }
        var firstFinished = false
        let first = Task {
            defer { firstFinished = true }
            return try await backend.generateSuggestions(for: request)
        }
        defer { first.cancel(); backend.unload() }
        try await waitFor { FileManager.default.fileExists(atPath: active.path) }
        first.cancel()
        try await waitFor { drain.entered }
        try await waitFor { FileManager.default.fileExists(atPath: replied.path) }
        try await waitFor { firstFinished }
        do { _ = try await first.value; XCTFail("Accepted a cancelled active request") } catch is CancellationError {}

        var nextFinished = false
        let next = Task {
            defer { nextFinished = true }
            return try await backend.generateSuggestions(for: request)
        }
        defer { next.cancel() }
        try await waitFor { enqueued.withLock { $0 } == 2 }
        XCTAssertFalse(nextFinished)
        XCTAssertFalse(FileManager.default.fileExists(atPath: successor.path))
        XCTAssertEqual(launches.withLock { $0 }, 1)

        drain.open()
        let result = try await next.value
        XCTAssertEqual(result.suggestions.map(\.text), ["successor reply"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: successor.path))
        XCTAssertEqual(launches.withLock { $0 }, wrongTag ? 2 : 1)
        XCTAssertFalse(drain.timedOut)
    }

    func testUnloadCompletesActiveRequestBeforeBlockedLaunchIsReleased() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let launchGate = WorkerGate()
        defer { launchGate.open() }
        let enqueued = OSAllocatedUnfairLock(initialState: 0)
        let launches = OSAllocatedUnfairLock(initialState: 0)
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config, onEnqueue: { enqueued.withLock { $0 += 1 } }) {
            let first = launches.withLock { count in count += 1; return count == 1 }
            if first, !launchGate.wait() { throw LocalModelFailure.timeout }
            let script = first ? #"""
                read -r id line || exit 1
                : > "$1"
                printf '%s\t["old reply"]\n' "$id"
                read -r line
                """# : #"""
                read -r id line || exit 1
                printf '%s\t["new reply"]\n' "$id"
                read -r line
                """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script, "fixture", marker.path], timeout: .seconds(20))
        }
        var firstFinished = false
        let first = Task {
            defer { firstFinished = true }
            return try await backend.generateSuggestions(for: request)
        }
        defer { first.cancel(); backend.unload() }
        try await waitFor { launchGate.entered }
        var queuedFinished = 0
        let queued = (0..<16).map { _ in
            Task {
                defer { queuedFinished += 1 }
                return try await backend.generateSuggestions(for: request)
            }
        }
        defer { for job in queued { job.cancel() } }
        try await waitFor { enqueued.withLock { $0 } == queued.count + 1 }
        for (index, job) in queued.enumerated() where index.isMultiple(of: 2) { job.cancel() }
        backend.unload()
        try await waitFor { firstFinished && queuedFinished == queued.count }
        do { _ = try await first.value; XCTFail("Accepted a request invalidated during launch") } catch is CancellationError {}
        for job in queued {
            do { _ = try await job.value; XCTFail("Accepted obsolete queued input") } catch is CancellationError {}
        }

        var nextFinished = false
        let next = Task {
            defer { nextFinished = true }
            return try await backend.generateSuggestions(for: request)
        }
        defer { next.cancel() }
        try await waitFor { enqueued.withLock { $0 } == queued.count + 2 }
        XCTAssertFalse(nextFinished)
        XCTAssertEqual(launches.withLock { $0 }, 1)
        launchGate.open()
        let result = try await next.value
        XCTAssertEqual(result.suggestions.map(\.text), ["new reply"])
        XCTAssertEqual(launches.withLock { $0 }, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "An invalidated launch must not receive stale chat input")
        XCTAssertFalse(launchGate.timedOut)
    }

    func testPressureDrainsAdmittedRequestsBeforeReleasingWorker() async throws {
        let launchGate = WorkerGate()
        defer { launchGate.open() }
        let enqueued = OSAllocatedUnfairLock(initialState: 0)
        let launches = OSAllocatedUnfairLock(initialState: 0)
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config, onEnqueue: { enqueued.withLock { $0 += 1 } }) {
            let firstLaunch = launches.withLock { count in count += 1; return count == 1 }
            if firstLaunch, !launchGate.wait() { throw LocalModelFailure.timeout }
            let script = #"""
                while read -r id line; do
                    if [ "$id" = 1 ]; then reply="$1"; else reply="queued reply"; fi
                    printf '%s\t["%s"]\n' "$id" "$reply"
                done
                """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script, "fixture", firstLaunch ? "first reply" : "fresh reply"],
                timeout: .seconds(20))
        }
        let first = Task { try await backend.generateSuggestions(for: request) }
        defer { first.cancel(); backend.unload() }
        try await waitFor { launchGate.entered }
        let next = Task { try await backend.generateSuggestions(for: request) }
        defer { next.cancel() }
        try await waitFor { enqueued.withLock { $0 } == 2 }

        // Both requests already own a place on the worker queue. Avoid
        // reloading the entire model between them just to free it again.
        backend.setMemoryPressure(true)
        XCTAssertEqual(launches.withLock { $0 }, 1)
        launchGate.open()
        let initial = try await first.value
        XCTAssertEqual(initial.suggestions.map(\.text), ["first reply"])
        let queued = try await next.value
        XCTAssertEqual(queued.suggestions.map(\.text), ["queued reply"])
        XCTAssertEqual(launches.withLock { $0 }, 1)
        let fresh = try await backend.generateSuggestions(for: request)
        XCTAssertEqual(fresh.suggestions.map(\.text), ["fresh reply"])
        XCTAssertEqual(launches.withLock { $0 }, 2)
        XCTAssertFalse(launchGate.timedOut)
    }

    func testMemoryPressureSuppressesQueuedAndNewPrewarms() async throws {
        let launchGate = WorkerGate()
        defer { launchGate.open() }
        let launches = OSAllocatedUnfairLock(initialState: 0)
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config) {
            let first = launches.withLock { count in count += 1; return count == 1 }
            if first, !launchGate.wait() { throw LocalModelFailure.timeout }
            throw LocalModelFailure.unavailable
        }
        defer { backend.unload() }
        backend.prewarm()
        try await waitFor { launchGate.entered }
        backend.prewarm()
        backend.setMemoryPressure(true)
        backend.prewarm()
        launchGate.open()

        // Only the already-started launch and the foreground request can run.
        // Failing both keeps a reused worker from hiding a speculative start.
        do {
            _ = try await backend.generateSuggestions(for: request)
            XCTFail("Accepted a request without a worker")
        } catch LocalModelFailure.unavailable {}
        XCTAssertEqual(launches.withLock { $0 }, 2)
        XCTAssertFalse(launchGate.timedOut)
    }

    func testPressureRejectsOptionalWorkEvenIfItPassedTheInitialCheck() async throws {
        let gate = WorkerGate()
        let launches = OSAllocatedUnfairLock(initialState: 0)
        let enqueued = OSAllocatedUnfairLock(initialState: 0)
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config, onEnqueue: { enqueued.withLock { $0 += 1 } }) {
            let first = launches.withLock { count in count += 1; return count == 1 }
            if first, !gate.wait() { throw LocalModelFailure.timeout }
            throw LocalModelFailure.unavailable
        }
        defer { gate.open(); backend.unload() }
        backend.prewarm()
        try await waitFor { gate.entered }
        var preview = request
        preview.isLocalPreview = true
        let queued = Task { try await backend.generateSuggestions(for: preview) }
        defer { queued.cancel() }
        try await waitFor { enqueued.withLock { $0 } == 1 }
        backend.setMemoryPressure(true)
        gate.open()
        do {
            _ = try await queued.value
            XCTFail("A queued preview started under pressure")
        } catch is CancellationError {}
        do {
            _ = try await backend.generateSuggestions(for: preview)
            XCTFail("A late preview was admitted under pressure")
        } catch is CancellationError {}
        XCTAssertEqual(enqueued.withLock { $0 }, 1)
        XCTAssertEqual(launches.withLock { $0 }, 1)
        XCTAssertFalse(gate.timedOut)
    }

    func testPressureKeepsQueuedPreparationOnlyWhileRejoined() async throws {
        enum Phase { case away, rejoined, leftAgain }
        for phase in [Phase.away, .rejoined, .leftAgain] {
            let gate = WorkerGate()
            let enqueued = OSAllocatedUnfairLock(initialState: false)
            var config = AutospeakConfig()
            config.usesLocalModel = true
            let backend = LocalSuggestionBackend(config: config, onEnqueue: { enqueued.withLock { $0 = true } }) {
                guard gate.wait() else { throw LocalModelFailure.timeout }
                let script = #"""
                    read -r id line || exit 1
                    printf '%s\t["queued reply"]\n' "$id"
                    """#
                return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", script], timeout: .seconds(5))
            }
            let prepared = PreparedReplies(clock: { Date() })
            defer { gate.open(); prepared.clear(); backend.unload() }
            backend.prewarm()
            try await waitFor { gate.entered }
            let ticket = PreparedReplies.Ticket(chat: "chat", revision: "turn", expires: Date().addingTimeInterval(30))
            let task = prepared.start(ticket, provider: backend, request: request, localDelay: .zero,
                                      permitsBackgroundStart: { true })
            try await waitFor { enqueued.withLock { $0 } }
            if phase != .away {
                var lookup = Optional(ticket)
                XCTAssertNotNil(prepared.rejoin(&lookup))
                if phase == .leftAgain { prepared.leave() }
            }
            prepared.trim()
            backend.setMemoryPressure(true)
            gate.open()
            if phase == .rejoined {
                let reply = try await task.value
                XCTAssertEqual(reply.suggestions.map(\.text), ["queued reply"])
            } else {
                do { _ = try await task.value; XCTFail("An away job survived memory pressure") }
                catch is CancellationError {}
            }
            XCTAssertFalse(gate.timedOut)
        }
    }

    func testPrewarmResumesWhenMemoryPressureReturnsToNormal() async throws {
        let launchGate = WorkerGate()
        defer { launchGate.open() }
        let launches = OSAllocatedUnfairLock(initialState: 0)
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let backend = LocalSuggestionBackend(config: config) {
            launches.withLock { $0 += 1 }
            guard launchGate.wait() else { throw LocalModelFailure.timeout }
            let script = #"""
                printf '\006'
                while read -r id line; do
                    printf '%s\t["prewarmed reply"]\n' "$id"
                done
                """#
            return try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script], timeout: .seconds(20), waitsForReady: true)
        }
        defer { backend.unload() }
        backend.setMemoryPressure(true)
        backend.setMemoryPressure(false)
        backend.prewarm()
        try await waitFor { launchGate.entered }
        XCTAssertEqual(launches.withLock { $0 }, 1)
        launchGate.open()
        let result = try await backend.generateSuggestions(for: request)
        XCTAssertEqual(result.suggestions.map(\.text), ["prewarmed reply"])
        XCTAssertEqual(launches.withLock { $0 }, 1)
        XCTAssertFalse(launchGate.timedOut)
    }

    func testReplyLimitIncludesProgressAndRejectsExtraNewlines() throws {
        let progress = String(repeating: "\u{16}", count: 32_768)
        for output in [progress + "1\t[]\n", "1\t[]\n\n", "1\t[\n\"split\"]\n", "[]\n"] {
            let worker = try LocalModelWorker(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", #"read -r line && printf '%s' "$1""#, "fixture", output], timeout: .seconds(3))
            XCTAssertThrowsError(try worker.exchange(Data("[]\n".utf8)))
            XCTAssertFalse(worker.isRunning)
        }
    }
}
