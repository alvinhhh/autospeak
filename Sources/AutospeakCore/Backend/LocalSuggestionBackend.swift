import Darwin
import Foundation
import os

/// Only the serial queue touches the worker. Each complete request consumes
/// exactly one response, including after cancellation, to keep replies isolated.
public final class LocalSuggestionBackend: SuggestionBackend, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.alvin.autospeak.inference", qos: .userInitiated)
    private typealias Reply = CheckedContinuation<[String], any Error>

    private struct Request {
        let input: Data
        let reply: Reply
        let isPreview: Bool
        var wakeup: PipeWakeup?
    }

    private struct State {
        var config: AutospeakConfig
        var generation: UInt64 = 0
        var underMemoryPressure = false
        var prewarmGeneration: UInt64? {
            !underMemoryPressure && config.canPrewarmLocalWorker ? generation : nil
        }
        // Removing an entry transfers sole ownership of its continuation.
        // A queued block holds only the id, so cancellation drops its input.
        var requests: [UUID: Request] = [:]
    }
    private let state: OSAllocatedUnfairLock<State>
    private let launch: @Sendable () throws -> LocalModelWorker
    private let onEnqueue: @Sendable () -> Void
    private var worker: LocalModelWorker?
    private var idle: DispatchWorkItem?

    public convenience init(config: AutospeakConfig, application: Bundle = .main) {
        let helper = LocalModel.helper(in: application)
        self.init(config: config) {
            guard let executable = helper, LocalModel.installed else { throw LocalModelFailure.unavailable }
            return try LocalModelWorker(executable: executable, arguments: [LocalModel.modelURL.path, LocalModel.digest, "--ready"],
                                        waitsForReady: true)
        }
    }

    init(config: AutospeakConfig, onEnqueue: @escaping @Sendable () -> Void = {},
         launch: @escaping @Sendable () throws -> LocalModelWorker) {
        state = OSAllocatedUnfairLock(initialState: State(config: config))
        self.onEnqueue = onEnqueue
        self.launch = launch
    }

    public func updateConfig(_ newValue: AutospeakConfig) {
        let cancelled = state.withLock {
            $0.config = newValue
            return newValue.canUseLocalWorker ? [] : invalidate(&$0)
        }
        for reply in cancelled { reply.resume(throwing: CancellationError()) }
    }

    public func prewarm() {
        guard let generation = state.withLock({ $0.prewarmGeneration }) else { return }
        queue.async { [self] in
            guard state.withLock({ $0.prewarmGeneration == generation }) else { return }
            if worker?.isRunning != true { worker = try? launch() }
            releaseWhenIdle()
        }
    }

    public func unload() {
        let cancelled = state.withLock { invalidate(&$0) }
        for reply in cancelled { reply.resume(throwing: CancellationError()) }
    }

    /// Stop speculative starts immediately. Let the serial queue finish
    /// active and queued foreground requests before releasing the model.
    public func setMemoryPressure(_ elevated: Bool) {
        let skipped = state.withLock { state -> [Reply] in
            guard elevated || state.underMemoryPressure else { return [] }
            state.underMemoryPressure = elevated
            queue.async { [self] in
                if elevated { releaseWorker() }
                else { releaseWhenIdle() }
            }
            guard elevated else { return [] }
            let queued = state.requests.compactMap { id, request in
                request.isPreview && request.wakeup == nil ? id : nil
            }
            return queued.compactMap { state.requests.removeValue(forKey: $0)?.reply }
        }
        for reply in skipped { reply.resume(throwing: CancellationError()) }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        state.withLock { $0.generation == generation }
    }

    // Queue cleanup before admitting another generation. Wake the blocked
    // exchange directly, since it owns the queue until it finishes.
    private func invalidate(_ state: inout State) -> [Reply] {
        state.generation &+= 1
        let replies = state.requests.values.map { request in
            request.wakeup?.signal()
            return request.reply
        }
        state.requests.removeAll()
        queue.async { [self] in releaseWorker() }
        return replies
    }

    private func releaseWorker() {
        idle?.cancel()
        idle = nil
        worker = nil
    }

    private func releaseWhenIdle() {
        idle?.cancel()
        guard worker != nil else { idle = nil; return }
        let item = DispatchWorkItem { [weak self] in self?.worker = nil }
        idle = item
        // Keep the next keystrokes in a typing burst from reloading the model.
        let seconds = state.withLock { $0.underMemoryPressure ? 2 : 90 }
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: item)
    }

    public func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        let (cfg, generation) = state.withLock { ($0.config, $0.generation) }
        guard cfg.canUseLocalWorker, request.mode == .ambientGhost else { throw LocalModelFailure.unavailable }
        try Task.checkCancellation()
        guard let turn = LocalReply(request, config: cfg) else { return .init(suggestions: []) }
        let input = try JSONEncoder().encode(turn.input) + Data([10])
        let id = UUID()
        let choices: [String] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let admitted = state.withLock { state in
                    guard state.generation == generation, !Task.isCancelled,
                          !(request.isLocalPreview && state.underMemoryPressure) else { return false }
                    state.requests[id] = Request(input: input, reply: continuation, isPreview: request.isLocalPreview)
                    queue.async { [self] in perform(id) }
                    return true
                }
                if admitted { onEnqueue() }
                else { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let reply = self.state.withLock { state in
                // An unload must never observe a missing entry while its
                // worker is still eligible to send the cancelled input.
                state.requests[id]?.wakeup?.signal()
                return state.requests.removeValue(forKey: id)?.reply
            }
            reply?.resume(throwing: CancellationError())
        }
        try Task.checkCancellation()
        let result = turn.bundle(from: choices)
        try Task.checkCancellation()
        guard isCurrent(generation) else { throw CancellationError() }
        return result
    }

    // Only the active exchange needs a pipe. The caller can leave while this
    // queue drains its tagged reply or disposes of a partial or stalled frame.
    private func perform(_ id: UUID) {
        let active = state.withLock { state -> (Data, PipeWakeup)? in
            guard let input = state.requests[id]?.input else { return nil }
            let wakeup = PipeWakeup()
            state.requests[id]?.wakeup = wakeup
            return (input, wakeup)
        }
        guard let (input, cancellation) = active else { return }
        defer { releaseWhenIdle() }
        let result: Result<[String], any Error>
        do {
            guard !cancellation.isSignalled else { return }
            if worker?.isRunning != true { worker = try launch() }
            guard !cancellation.isSignalled else { return }
            guard let worker else { throw LocalModelFailure.unavailable }
            result = .success(try worker.exchange(input, cancellation: cancellation))
        } catch {
            worker = nil
            result = .failure((error as? LocalModelFailure) ?? LocalModelFailure.inference)
        }
        let reply = state.withLock { $0.requests.removeValue(forKey: id)?.reply }
        reply?.resume(with: result)
    }
}

final class LocalModelWorker {
    typealias Wait = (PipeWakeup, inout pollfd, ContinuousClock.Instant, Bool) -> Int32
    private let child: LocalChild
    private let input: FileHandle
    private let output: FileHandle
    private let timeout: Duration
    private let wait: Wait
    private var readyBy: ContinuousClock.Instant?
    private var sequence: UInt64 = 0
    var isRunning: Bool {
        guard child.isRunning else { return false }
        guard let readyBy, readyBy <= .now else { return true }
        // A prewarmed model may have signalled readiness long before the
        // first draft. Only keep an overdue worker if that byte is waiting.
        var stream = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
        return poll(&stream, 1, 0) > 0 && stream.revents & Int16(POLLIN) != 0
    }

    init(executable: URL, arguments: [String], timeout: Duration = .seconds(40), waitsForReady: Bool = false,
         wait: @escaping Wait = { wakeup, stream, deadline, observing in
             wakeup.wait(&stream, until: deadline, observing: observing)
         }) throws {
        let (childInput, writer) = try Self.makePipe()
        let (reader, childOutput) = try Self.makePipe()
        defer {
            try? childInput.close()
            try? childOutput.close()
        }
        input = writer
        output = reader
        self.timeout = timeout
        self.wait = wait
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw LocalModelFailure.inference }
        for handle in [input, output] {
            let fd = handle.fileDescriptor
            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw LocalModelFailure.inference }
        }
        child = try LocalChild(executable: executable, arguments: arguments, input: childInput, output: childOutput)
        if waitsForReady { readyBy = .now + timeout }
    }

    private static func makePipe() throws -> (FileHandle, FileHandle) {
        var pair: [Int32] = [-1, -1]
        guard pipe(&pair) == 0 else { throw LocalModelFailure.inference }
        let handles = (FileHandle(fileDescriptor: pair[0], closeOnDealloc: true),
                       FileHandle(fileDescriptor: pair[1], closeOnDealloc: true))
        for fd in pair {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw LocalModelFailure.inference }
        }
        return handles
    }

    func exchange(_ request: Data, cancellation: PipeWakeup = PipeWakeup()) throws -> [String] {
        do { return try transact(request, cancellation: cancellation) }
        catch {
            child.stop()
            throw error
        }
    }

    private func transact(_ payload: Data, cancellation: PipeWakeup) throws -> [String] {
        // The prefix is transport metadata, never a conversation or draft ID.
        // A prior reply can arrive even after the pre-write poll succeeds.
        guard isRunning, sequence < .max else { throw LocalModelFailure.inference }
        sequence += 1
        let prefix = Data("\(sequence)\t".utf8)
        guard payload.count <= 1_048_576 - prefix.count, payload.last == 10,
              !payload.dropLast().contains(10) else { throw LocalModelFailure.inference }
        let request = prefix + payload
        let now = ContinuousClock.now
        let stop = now + .seconds(240)
        // A cancelled draft must not give a hung model a fresh load budget.
        // If an older readiness signal is buffered, consume it immediately.
        var deadline = min(stop, readyBy.flatMap { $0 > now ? $0 : nil } ?? now + timeout)
        let writer = input.fileDescriptor
        let reader = output.fileDescriptor
        var sent = 0
        var interrupted = false
        var bytes = Data()
        var received = 0
        var buffer = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline {
            // A cancelled draft can be dropped immediately while the model
            // loads. Don't write stale chat input or restart a cold helper.
            let writing = readyBy == nil && sent < request.count
            let cancelled = cancellation.isSignalled
            if !interrupted, cancelled {
                if sent == 0 { return [] }
                // A partial frame cannot be retracted. Never finish sending a
                // cancelled draft or append another request to its prefix.
                guard !writing else { throw CancellationError() }
                var newline: UInt8 = 10
                guard write(writer, &newline, 1) == 1 else { throw CancellationError() }
                interrupted = true
                deadline = min(deadline, ContinuousClock.now + .milliseconds(600))
            }
            var descriptor = pollfd(fd: writing ? writer : reader, events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
            let ready = wait(cancellation, &descriptor, deadline, !cancelled)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw LocalModelFailure.inference }
            if writing {
                // A reply is only valid after the entire request. Reject any
                // leftover output, including a second line in a separate read.
                var pending = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
                let count = poll(&pending, 1, 0)
                if count < 0 && errno == EINTR { continue }
                guard count == 0 else { throw LocalModelFailure.inference }
                if cancellation.isSignalled { continue }
            }
            let n = writing ? request.withUnsafeBytes {
                write(writer, $0.baseAddress!.advanced(by: sent), $0.count - sent)
            } : read(reader, &buffer, buffer.count)
            if n == -1 && (errno == EAGAIN || errno == EINTR) { continue }
            guard n > 0 else { throw LocalModelFailure.inference }
            if writing { sent += n; continue }
            if readyBy != nil {
                guard n == 1, buffer[0] == 0x06 else { throw LocalModelFailure.inference }
                readyBy = nil
                // Loading and verifying weights shouldn't use up the first
                // reply's inactivity budget. Keep the overall deadline.
                deadline = min(stop, ContinuousClock.now + timeout)
                continue
            }
            received += n
            guard received <= 32_768 else { throw LocalModelFailure.inference }
            let part = buffer[..<n]
            let data = bytes.isEmpty ? part.drop(while: { $0 == 0x16 }) : part
            if data.count != n, !interrupted {
                // Only completed batches extend the inactivity deadline.
                deadline = min(stop, ContinuousClock.now + timeout)
            }
            if let newline = data.firstIndex(of: 10), newline != data.endIndex - 1 {
                throw LocalModelFailure.inference
            }
            bytes.append(contentsOf: data)
            if bytes.last == 10 {
                guard bytes.starts(with: prefix),
                      let values = try? JSONDecoder().decode([String].self, from: bytes.dropFirst(prefix.count)),
                      values.count <= 3 else {
                    throw LocalModelFailure.inference
                }
                return cancellation.isSignalled ? [] : values
            }
        }
        throw LocalModelFailure.timeout
    }
}

/// Own the helper's process group until all signals have been sent. Foundation
/// Process reaps the leader independently, making delayed PID-based kills unsafe.
private final class LocalChild {
    private let owner: OSAllocatedUnfairLock<pid_t>
    private let exitSource: DispatchSourceProcess
    var isRunning: Bool { owner.withLock { $0 > 0 } }

    init(executable: URL, arguments: [String], input: FileHandle, output: FileHandle) throws {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw LocalModelFailure.inference }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let directory = executable.deletingLastPathComponent().path
        let changeDirectory: Int32
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            changeDirectory = posix_spawn_file_actions_addchdir(&actions, directory)
        } else {
            changeDirectory = posix_spawn_file_actions_addchdir_np(&actions, directory)
        }
        #else
        changeDirectory = posix_spawn_file_actions_addchdir_np(&actions, directory)
        #endif
        guard changeDirectory == 0,
              posix_spawn_file_actions_adddup2(&actions, input.fileDescriptor, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
        else { throw LocalModelFailure.inference }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { throw LocalModelFailure.inference }
        defer { posix_spawnattr_destroy(&attr) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attr, flags) == 0, posix_spawnattr_setpgroup(&attr, 0) == 0
        else { throw LocalModelFailure.inference }

        let environment = ["PATH=/usr/bin:/bin", "HOME=\(NSHomeDirectory())", "TMPDIR=\(NSTemporaryDirectory())"]
        var argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) }
        var env: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) }
        defer {
            for ptr in argv { free(ptr) }
            for ptr in env { free(ptr) }
        }
        guard !argv.contains(nil), !env.contains(nil) else { throw LocalModelFailure.inference }
        argv.append(nil)
        env.append(nil)
        var pid: pid_t = 0
        let status = withExtendedLifetime((input, output)) {
            posix_spawn(&pid, executable.path, &actions, &attr, &argv, &env)
        }
        guard status == 0, pid > 0 else { throw LocalModelFailure.inference }
        let owner = OSAllocatedUnfairLock(initialState: pid)
        self.owner = owner
        exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        exitSource.setEventHandler { Self.stop(owner) }
        exitSource.activate()
    }

    deinit { stop() }

    func stop() {
        exitSource.cancel()
        Self.stop(owner)
    }

    private static func stop(_ owner: OSAllocatedUnfairLock<pid_t>) {
        // Exit notification, timeout and unload can race. Only the winner
        // signals the group and reaps the child. Never wait on the UI thread.
        let pid = owner.withLock { value in
            defer { value = 0 }
            return value
        }
        guard pid > 0 else { return }
        _ = kill(-pid, SIGKILL)
        DispatchQueue.global(qos: .utility).async {
            while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
        }
    }
}
