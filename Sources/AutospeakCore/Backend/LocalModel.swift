import CryptoKit
import Darwin
import Foundation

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

    /// The model is optional. A download is initiated only by the button in Settings.
    public static func download() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 900
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (url, response) = try await session.download(from: source)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https" else { throw URLError(.badServerResponse) }
        try verify(url, bytes: size, digest: digest)
        try Task.checkCancellation()
        let fm = FileManager.default
        for path in [modelDirectory.deletingLastPathComponent(), modelDirectory] {
            if mkdir(path.path, 0o700) != 0 && errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
            var st = stat()
            guard lstat(path.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
                  st.st_uid == getuid(), st.st_mode & 0o022 == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try fm.moveItem(at: url, to: modelURL)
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

enum LocalModelFailure: Error, LocalizedError {
    case unavailable, inference, timeout
    var errorDescription: String? {
        switch self {
        case .unavailable: "On-device model unavailable. Check Suggestions in Settings."
        case .inference: "Couldn’t run the on-device model. Check the model in Settings."
        case .timeout: "On-device reply timed out. Try a shorter history."
        }
    }
}
