import CryptoKit
import Darwin
import Foundation
import os

public enum LocalModel {
    public static let name = "LFM2.5 1.2B"
    static let filename = "LFM2.5-1.2B-Instruct-Q4_K_M.gguf"
    static let size = 730_895_168
    static let digest = "b1b3de114215d9507409a662a501a631095a479a419584e8a2ded6304b19b4f5"
    private static let source = URL(string: "https://huggingface.co/LiquidAI/LFM2.5-1.2B-Instruct-GGUF/resolve/8ed288026e23958ad9dfa92d53ed773a8eee7125/" + filename)!

    static var modelDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Autospeak/Models", isDirectory: true)
    }

    static var modelURL: URL { modelDirectory.appendingPathComponent(filename) }

    static func helper(in app: Bundle) -> URL? {
        guard app.bundleIdentifier == "com.alvin.autospeak",
              let url = app.url(forAuxiliaryExecutable: "AutospeakInference"),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }
    public static var supported: Bool { helper(in: .main) != nil }

    public static var installed: Bool {
        var st = stat()
        return lstat(modelURL.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG &&
            st.st_uid == getuid() && st.st_mode & 0o022 == 0 && st.st_size == size
    }

    public enum DownloadProgress: Equatable, Sendable {
        case downloading(Int), verifying
    }

    /// Nothing is fetched until the user chooses Download in setup or Settings.
    public static func download(report: @escaping @Sendable (DownloadProgress) -> Void = { _ in }) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 900
        try await download(from: source, to: modelURL, bytes: size, digest: digest, config: config, report: report)
    }

    public static func checkInstallation() async throws {
        guard installed else { throw URLError(.cannotOpenFile) }
        try verify(modelURL, bytes: size, digest: digest)
    }

    static func download(from source: URL, to destination: URL, bytes: Int, digest: String,
                         config: URLSessionConfiguration, report: @escaping @Sendable (DownloadProgress) -> Void) async throws {
        try Task.checkCancellation()
        guard source.scheme == "https", bytes > 0 else { throw URLError(.badURL) }
        let directory = destination.deletingLastPathComponent()
        for path in [directory.deletingLastPathComponent(), directory] {
            if mkdir(path.path, 0o700) != 0 && errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
            var st = stat()
            guard lstat(path.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
                  st.st_uid == getuid(), st.st_mode & 0o022 == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }
        try checkDestination(destination)
        // Publish only a complete, verified file. A cancelled or failed retry
        // must leave any previously installed model untouched.
        let fm = FileManager.default
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: directory, create: true)
        defer { try? fm.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent(filename)
        report(.downloading(0))
        try await ModelTransfer.fetch(source, config: config, to: temporary, bytes: bytes, report: report)
        try Task.checkCancellation()
        report(.verifying)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try verify(temporary, bytes: bytes, digest: digest)
        try Task.checkCancellation()
        try checkDestination(destination)
        guard rename(temporary.path, destination.path) == 0 else {
            throw CocoaError(errno == ENOSPC ? .fileWriteOutOfSpace : .fileWriteUnknown)
        }
    }

    private static func checkDestination(_ destination: URL) throws {
        var st = stat()
        if lstat(destination.path, &st) == 0 {
            guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1 else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } else if errno != ENOENT { throw CocoaError(.fileWriteNoPermission) }
    }

    static func verify(_ url: URL, bytes: Int, digest: String) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_size == bytes else { throw URLError(.cannotDecodeContentData) }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw URLError(.cannotOpenFile) }
        defer { close(fd) }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            try Task.checkCancellation()
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw URLError(.cannotDecodeContentData) }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw URLError(.cannotDecodeContentData)
        }
    }
}

/// Coalesce networking callbacks to at most one UI update per percent.
private final class ModelTransfer: NSObject, URLSessionDownloadDelegate {
    let bytes: Int64
    let file: URL
    let completion: CheckedContinuation<Void, Error>
    let report: @Sendable (LocalModel.DownloadProgress) -> Void
    let latest = OSAllocatedUnfairLock(initialState: 0)
    let outcome = OSAllocatedUnfairLock<Result<Void, Error>>(initialState: .failure(URLError(.badServerResponse)))

    init(bytes: Int, file: URL, completion: CheckedContinuation<Void, Error>,
         report: @escaping @Sendable (LocalModel.DownloadProgress) -> Void) {
        self.bytes = Int64(bytes)
        self.file = file
        self.completion = completion
        self.report = report
    }

    /// The async download convenience method can bypass didWriteData. Create
    /// a delegate-backed task so cancellation and progress refer to one transfer.
    static func fetch(_ source: URL, config: URLSessionConfiguration, to file: URL, bytes: Int,
                      report: @escaping @Sendable (LocalModel.DownloadProgress) -> Void) async throws {
        let running = OSAllocatedUnfairLock<URLSessionDownloadTask?>(initialState: nil)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { completion in
                let delegate = ModelTransfer(bytes: bytes, file: file, completion: completion, report: report)
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: source)
                running.withLock { $0 = task }
                if Task.isCancelled { task.cancel() } else { task.resume() }
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            running.withLock { $0 }?.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard written <= bytes, expected <= bytes else { downloadTask.cancel(); return }
        let percent = Int(100 * written / bytes)
        if latest.withLock({ old in
            guard percent > old else { return false }
            old = percent
            return true
        }) { report(.downloading(percent)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https" else { return }
        let result = Result { try FileManager.default.moveItem(at: location, to: file) }
        outcome.withLock { $0 = result }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { completion.resume(throwing: error) }
        else { completion.resume(with: outcome.withLock { $0 }) }
    }
}

enum LocalModelFailure: Error, LocalizedError {
    case unavailable, inference, timeout
    var errorDescription: String? {
        switch self {
        case .unavailable: "On-device model unavailable. Check Models in Settings."
        case .inference: "Couldn’t run the on-device model. Check the model in Settings."
        case .timeout: "On-device reply timed out. Try a shorter history."
        }
    }
}
