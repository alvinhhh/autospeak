import Darwin
import Foundation
import os

/// Only the serial queue touches the worker. Each complete request consumes
/// exactly one response, including after cancellation, to keep replies isolated.
public final class LocalSuggestionBackend: SuggestionBackend, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.alvin.autospeak.inference", qos: .userInitiated)
    private let config: OSAllocatedUnfairLock<AutospeakConfig>
    private let launch: @Sendable () throws -> LocalModelWorker
    private var worker: LocalModelWorker?
    private var idle: DispatchWorkItem?

    public convenience init(config: AutospeakConfig, application: Bundle = .main) {
        let helper = LocalModel.helper(in: application)
        self.init(config: config) {
            guard let executable = helper, LocalModel.installed else { throw LocalModelFailure.unavailable }
            return try LocalModelWorker(executable: executable, arguments: [LocalModel.modelURL.path, LocalModel.digest],
                                        waitsForReady: true)
        }
    }

    init(config: AutospeakConfig, launch: @escaping @Sendable () throws -> LocalModelWorker) {
        self.config = OSAllocatedUnfairLock(initialState: config)
        self.launch = launch
    }

    public func updateConfig(_ newValue: AutospeakConfig) {
        config.withLock { $0 = newValue }
        if !newValue.canUseLocalWorker { unload() }
    }

    public func prewarm() {
        queue.async { [self] in
            guard config.withLock({ $0.canUseLocalWorker }) else { return }
            if worker?.isRunning != true { worker = try? launch() }
            releaseWhenIdle()
        }
    }

    public func unload() {
        queue.async { [self] in
            idle?.cancel()
            idle = nil
            worker = nil
        }
    }

    private func releaseWhenIdle() {
        idle?.cancel()
        guard worker != nil else { idle = nil; return }
        let item = DispatchWorkItem { [weak self] in self?.worker = nil }
        idle = item
        queue.asyncAfter(deadline: .now() + 90, execute: item)
    }

    public func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        let cfg = config.withLock { $0 }
        guard cfg.canUseLocalWorker, request.mode == .ambientGhost else { throw LocalModelFailure.unavailable }
        try Task.checkCancellation()
        guard let turn = LocalReply(request, config: cfg) else { return .init(suggestions: []) }
        let input = try JSONEncoder().encode(turn.input) + Data([10])
        let cancellation = PipeWakeup()
        let choices: [String] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !cancellation.isSignalled else { continuation.resume(throwing: CancellationError()); return }
                    defer { releaseWhenIdle() }
                    do {
                        if worker?.isRunning != true { worker = try launch() }
                        guard let worker else { throw LocalModelFailure.unavailable }
                        let response = try worker.exchange(input, cancellation: cancellation)
                        continuation.resume(returning: response)
                    } catch {
                        worker = nil
                        continuation.resume(throwing: (error as? LocalModelFailure) ?? LocalModelFailure.inference)
                    }
                }
            }
        } onCancel: {
            cancellation.signal()
        }
        try Task.checkCancellation()
        return turn.bundle(from: choices)
    }
}

final class LocalModelWorker {
    private let process = Process()
    private let input: FileHandle
    private let output: FileHandle
    private let timeout: Duration
    private var awaitingReady: Bool
    var isRunning: Bool { process.isRunning }

    init(executable: URL, arguments: [String], timeout: Duration = .seconds(40), waitsForReady: Bool = false) throws {
        let incoming = Pipe(), outgoing = Pipe()
        input = incoming.fileHandleForWriting
        output = outgoing.fileHandleForReading
        self.timeout = timeout
        awaitingReady = waitsForReady
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw LocalModelFailure.inference }
        for handle in [input, output] {
            let fd = handle.fileDescriptor
            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw LocalModelFailure.inference }
        }
        process.executableURL = executable
        process.arguments = arguments + (waitsForReady ? ["--ready"] : [])
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        process.standardInput = incoming
        process.standardOutput = outgoing
        process.standardError = FileHandle.nullDevice
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        process.qualityOfService = .userInitiated
        try process.run()
    }

    deinit {
        try? input.close()
        try? output.close()
        if process.isRunning { process.terminate() }
    }

    func exchange(_ request: Data, cancellation: PipeWakeup = PipeWakeup()) throws -> [String] {
        guard request.count <= 1_048_576, request.last == 10 else { throw LocalModelFailure.inference }
        let stop = ContinuousClock.now + .seconds(240)
        var deadline = min(stop, ContinuousClock.now + timeout)
        let writer = input.fileDescriptor
        let reader = output.fileDescriptor
        var sent = 0
        var interrupted = false
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline {
            // A cancelled draft can be dropped immediately while the model
            // loads. Don't write stale chat input or restart a cold helper.
            let writing = !awaitingReady && sent < request.count
            let cancelled = cancellation.isSignalled
            if !interrupted, cancelled {
                if sent == 0 { return [] }
                // Let the helper drop pending batches. A stuck helper is
                // discarded, so its next line can't belong to a newer request.
                deadline = min(deadline, ContinuousClock.now + .milliseconds(600))
                if !writing {
                    var newline: UInt8 = 10
                    interrupted = write(writer, &newline, 1) == 1
                }
            }
            var descriptor = pollfd(fd: writing ? writer : reader, events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
            let ready = cancellation.wait(&descriptor, until: deadline, observing: !cancelled)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw LocalModelFailure.inference }
            let n = writing ? request.withUnsafeBytes {
                write(writer, $0.baseAddress!.advanced(by: sent), $0.count - sent)
            } : read(reader, &buffer, buffer.count)
            if n == -1 && (errno == EAGAIN || errno == EINTR) { continue }
            guard n > 0 else { throw LocalModelFailure.inference }
            if writing { sent += n; continue }
            if awaitingReady {
                guard n == 1, buffer[0] == 0x06 else { throw LocalModelFailure.inference }
                awaitingReady = false
                // Loading and verifying weights shouldn't use up the first
                // reply's inactivity budget. Keep the overall deadline.
                deadline = min(stop, ContinuousClock.now + timeout)
                continue
            }
            let part = buffer[..<n]
            let data = bytes.isEmpty ? part.drop(while: { $0 == 0x16 }) : part
            if data.count != n, !interrupted {
                // Only completed batches extend the inactivity deadline.
                deadline = min(stop, ContinuousClock.now + timeout)
            }
            guard bytes.count + data.count <= 32_768 else { throw LocalModelFailure.inference }
            bytes.append(contentsOf: data)
            if bytes.last == 10 {
                guard let values = try? JSONDecoder().decode([String].self, from: bytes), values.count <= 3 else {
                    throw LocalModelFailure.inference
                }
                return values
            }
        }
        throw LocalModelFailure.timeout
    }
}
