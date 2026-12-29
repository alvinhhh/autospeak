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

    public static var installed: Bool { isInstalled(at: modelURL, bytes: size) }

    static func isInstalled(at url: URL, bytes: Int) -> Bool {
        guard (try? checkedDirectories(for: url)) != nil else { return false }
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG &&
            st.st_uid == getuid() && st.st_nlink == 1 && st.st_mode & 0o022 == 0 && st.st_size == bytes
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
        // Allow a slow but active connection to finish the 731 MB transfer.
        // A stalled connection still times out after a minute without data.
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 4 * 60 * 60
        try await download(from: source, to: modelURL, bytes: size, digest: digest, config: config, report: report)
    }

    public static func checkInstallation() async throws {
        try checkInstallation(at: modelURL, bytes: size, digest: digest)
    }

    static func checkInstallation(at url: URL, bytes: Int, digest: String) throws {
        guard isInstalled(at: url, bytes: bytes) else { throw URLError(.cannotOpenFile) }
        try verify(url, bytes: bytes, digest: digest)
        guard (try? checkedDirectories(for: url)) != nil else { throw URLError(.cannotOpenFile) }
    }

    private static func checkedDirectories(for file: URL, create: Bool = false) throws -> (parent: FileID, models: FileID) {
        func checkedID(_ directory: URL) throws -> FileID {
            if create && mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
            var st = stat()
            guard lstat(directory.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
                  st.st_uid == getuid(), st.st_mode & 0o022 == 0 else { throw CocoaError(.fileWriteNoPermission) }
            return FileID(st)
        }
        let models = file.deletingLastPathComponent()
        let parent = try checkedID(models.deletingLastPathComponent())
        return (parent, try checkedID(models))
    }

    static func download(from source: URL, to destination: URL, bytes: Int, digest: String,
                         config: URLSessionConfiguration, beforeCommit: @Sendable () throws -> Void = {},
                         report: @escaping @Sendable (DownloadProgress) -> Void) async throws {
        try Task.checkCancellation()
        guard source.scheme == "https", bytes > 0 else { throw URLError(.badURL) }
        let directory = destination.deletingLastPathComponent()
        let directories = try checkedDirectories(for: destination, create: true)
        // A second app instance must not race a repair or clean up a live transfer.
        // Closing the descriptor (including on process exit) releases the lock.
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(directoryFD) }
        guard flock(directoryFD, LOCK_EX | LOCK_NB) == 0 else { throw URLError(.resourceUnavailable) }
        var lockedDirectory = stat()
        guard fstat(directoryFD, &lockedDirectory) == 0, FileID(lockedDirectory) == directories.models,
              lockedDirectory.st_uid == getuid(), lockedDirectory.st_mode & 0o022 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let name = destination.lastPathComponent
        let original = try fileVersion(name, in: directoryFD)
        let temporary = ".autospeak-\(name).partial"
        // This name is reserved for interrupted downloads while we hold the lock.
        if try fileVersion(temporary, in: directoryFD) != nil, unlinkat(directoryFD, temporary, 0) != 0 {
            throw CocoaError(.fileWriteNoPermission)
        }
        try Task.checkCancellation()
        report(.downloading(0))
        let fd = openat(directoryFD, temporary, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw writeError() }
        defer { close(fd) }
        var staged = stat()
        guard fstat(fd, &staged) == 0 else { throw CocoaError(.fileWriteUnknown) }
        var cleanupID: FileID? = FileID(staged)
        defer {
            if let cleanupID, let current = try? fileVersion(temporary, in: directoryFD), current.id == cleanupID {
                unlinkat(directoryFD, temporary, 0)
            }
        }
        try await ModelTransfer.fetch(source, config: config, to: FileHandle(fileDescriptor: fd, closeOnDealloc: false),
                                      bytes: bytes, report: report)
        try Task.checkCancellation()
        report(.verifying)
        try Task.checkCancellation()
        guard fsync(fd) == 0 else { throw writeError() }
        let verified = try verify(fd, bytes: bytes, digest: digest)
        guard try fileVersion(name, in: directoryFD) == original else { throw URLError(.resourceUnavailable) }
        try beforeCommit()
        guard try checkedDirectories(for: destination) == directories,
              try fileVersion(temporary, in: directoryFD) == verified else {
            throw URLError(.resourceUnavailable)
        }
        try Task.checkCancellation()
        guard let original else {
            guard renameatx_np(directoryFD, temporary, directoryFD, name, UInt32(RENAME_EXCL)) == 0 else {
                throw writeError()
            }
            cleanupID = nil
            return
        }

        // macOS has no conditional replace-by-inode. Swap so we can put back a
        // late replacement instead of destroying it. The lock serializes app
        // instances, but cannot exclude repeated writes by another same-uid process.
        guard renameatx_np(directoryFD, temporary, directoryFD, name, UInt32(RENAME_SWAP)) == 0 else {
            throw writeError()
        }
        guard let displaced = try? fileVersion(temporary, in: directoryFD), displaced.matchesAfterRename(original) else {
            guard (try? fileVersion(name, in: directoryFD))?.id == FileID(staged),
                  renameatx_np(directoryFD, temporary, directoryFD, name, UInt32(RENAME_SWAP)) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            throw URLError(.resourceUnavailable)
        }
        cleanupID = displaced.id
    }

    private static func writeError() -> Error {
        if errno == EEXIST || errno == ENOENT { return URLError(.resourceUnavailable) }
        return CocoaError(errno == ENOSPC ? .fileWriteOutOfSpace : .fileWriteUnknown)
    }

    private struct FileID: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ st: stat) {
            device = st.st_dev
            inode = st.st_ino
        }
    }

    private struct FileVersion: Equatable {
        let id: FileID
        let size: off_t
        let modifiedSeconds, modifiedNanoseconds, changedSeconds, changedNanoseconds: Int

        init(_ st: stat) {
            id = FileID(st)
            size = st.st_size
            modifiedSeconds = st.st_mtimespec.tv_sec
            modifiedNanoseconds = st.st_mtimespec.tv_nsec
            changedSeconds = st.st_ctimespec.tv_sec
            changedNanoseconds = st.st_ctimespec.tv_nsec
        }

        // Renaming a file can change ctime.
        func matchesAfterRename(_ other: FileVersion) -> Bool {
            id == other.id && size == other.size && modifiedSeconds == other.modifiedSeconds &&
                modifiedNanoseconds == other.modifiedNanoseconds
        }
    }

    private static func fileVersion(_ path: String, in directoryFD: Int32) throws -> FileVersion? {
        var st = stat()
        if fstatat(directoryFD, path, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1 else {
                throw CocoaError(.fileWriteNoPermission)
            }
            return FileVersion(st)
        } else if errno != ENOENT { throw CocoaError(.fileWriteNoPermission) }
        return nil
    }

    static func verify(_ url: URL, bytes: Int, digest: String) throws {
        try Task.checkCancellation()
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw URLError(.cannotOpenFile) }
        defer { close(fd) }
        let verified = try verify(fd, bytes: bytes, digest: digest)
        guard try fileVersion(url.path, in: AT_FDCWD) == verified else { throw URLError(.cannotDecodeContentData) }
    }

    private static func verify(_ fd: Int32, bytes: Int, digest: String) throws -> FileVersion {
        try Task.checkCancellation()
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_nlink == 1, st.st_mode & 0o022 == 0, st.st_size == bytes, lseek(fd, 0, SEEK_SET) == 0 else {
            throw URLError(.cannotDecodeContentData)
        }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var remaining = bytes
        while true {
            try Task.checkCancellation()
            // Probe one byte for EOF even if another writer keeps appending.
            let limit = remaining == 0 ? 1 : min(remaining, buffer.count)
            let n = read(fd, &buffer, limit)
            if n == 0 && remaining == 0 { break }
            if n < 0 && errno == EINTR { continue }
            guard n > 0, n <= remaining else { throw URLError(.cannotDecodeContentData) }
            remaining -= n
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw URLError(.cannotDecodeContentData)
        }
        return FileVersion(st)
    }
}

/// Write directly to the pinned file. Only URLSession's default serial delegate
/// queue accesses the counters, error and file until didComplete resumes the caller.
private final class ModelTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let bytes: Int
    let file: FileHandle
    let completion: CheckedContinuation<Void, Error>
    let report: @Sendable (LocalModel.DownloadProgress) -> Void
    private let start: Int
    private var written: Int
    private var failure: Error?

    init(bytes: Int, file: FileHandle, start: Int, completion: CheckedContinuation<Void, Error>,
         report: @escaping @Sendable (LocalModel.DownloadProgress) -> Void) {
        self.bytes = bytes
        self.file = file
        self.start = start
        self.written = start
        self.completion = completion
        self.report = report
    }

    private static func isInterruption(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return error.code == .networkConnectionLost || error.code == .timedOut
    }

    static func fetch(_ source: URL, config: URLSessionConfiguration, to file: FileHandle, bytes: Int,
                      report: @escaping @Sendable (LocalModel.DownloadProgress) -> Void) async throws {
        do {
            try await transfer(source, config: config, to: file, bytes: bytes, start: 0, report: report)
        } catch where isInterruption(error) {
            // The previous delegate has finished. Continue once using the same
            // open file and directory lock. Never reopen an old partial file.
            try Task.checkCancellation()
            let offset = try file.offset()
            guard offset > 0, offset < UInt64(bytes) else { throw error }
            try await transfer(source, config: config, to: file, bytes: bytes, start: Int(offset), report: report)
        }
    }

    private static func transfer(_ source: URL, config: URLSessionConfiguration, to file: FileHandle,
                                 bytes: Int, start: Int,
                                 report: @escaping @Sendable (LocalModel.DownloadProgress) -> Void) async throws {
        let running = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { completion in
                let delegate = ModelTransfer(bytes: bytes, file: file, start: start, completion: completion, report: report)
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.dataTask(with: delegate.requestForDownload(URLRequest(url: source)))
                running.withLock { $0 = task }
                if Task.isCancelled { task.cancel() } else { task.resume() }
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            running.withLock { $0 }?.cancel()
        }
    }

    private func requestForDownload(_ request: URLRequest) -> URLRequest {
        var request = request
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if start > 0 { request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range") }
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard request.url?.scheme == "https" else {
            failure = URLError(.badServerResponse)
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(requestForDownload(request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else {
                throw URLError(.badServerResponse)
            }
            if http.statusCode == 206, start > 0 {
                let range = http.value(forHTTPHeaderField: "Content-Range")?.lowercased()
                guard range == "bytes \(start)-\(bytes - 1)/\(bytes)",
                      http.expectedContentLength < 0 || http.expectedContentLength == bytes - start else {
                    throw URLError(.badServerResponse)
                }
            } else {
                guard http.statusCode == 200, http.expectedContentLength <= bytes else {
                    throw URLError(.badServerResponse)
                }
                if start > 0 {
                    // A server may ignore Range and return the entire file.
                    try file.truncate(atOffset: 0)
                    try file.seek(toOffset: 0)
                    written = 0
                }
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard data.count <= bytes - written else { throw URLError(.cannotDecodeContentData) }
            try file.write(contentsOf: data)
            let previous = 100 * max(start, written) / bytes
            written += data.count
            let percent = 100 * written / bytes
            if percent > previous { report(.downloading(percent)) }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // The connection can drop after the last write. Only the full byte
        // count can proceed to the pinned checksum, including after a resume.
        if let failure {
            completion.resume(throwing: failure)
        } else if let error, written != bytes || !Self.isInterruption(error) {
            completion.resume(throwing: error)
        } else {
            completion.resume()
        }
    }
}

enum LocalModelFailure: Error, LocalizedError {
    case unavailable, inference, timeout
    var errorDescription: String? {
        switch self {
        case .unavailable: "Local model unavailable. Open Settings → Models."
        case .inference: "Local model failed. Select Verify in Settings → Models."
        case .timeout: "Local reply timed out. Try a shorter message history."
        }
    }
}
