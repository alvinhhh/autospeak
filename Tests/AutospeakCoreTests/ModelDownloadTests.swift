import CryptoKit
import Foundation
import os
import XCTest
@testable import AutospeakCore

/// Exercise URLSession download, progress, cancellation and validation with
/// deterministic local bytes. The test session never opens a network socket.
private final class ModelFixture: URLProtocol, @unchecked Sendable {
    static let payload = Data(repeating: 42, count: 512 * 1024)
    static let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let data = Self.payload
        let status = url.lastPathComponent == "error" ? 500 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "\(data.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.lastPathComponent == "disconnect" {
            client?.urlProtocol(self, didLoad: data.prefix(20))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if url.lastPathComponent == "partial" {
            client?.urlProtocol(self, didLoad: data.prefix(data.count / 2))
            return
        }
        for start in stride(from: 0, to: data.count, by: 16384) {
            client?.urlProtocol(self, didLoad: data[start..<(start + 16384)])
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ModelDownloadTests: XCTestCase, @unchecked Sendable {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var destination: URL { folder.appendingPathComponent("Models/test.gguf") }
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    private func install(_ name: String = "model", count: Int = ModelFixture.payload.count, digest: String = ModelFixture.digest,
                         report: @escaping @Sendable (LocalModel.DownloadProgress) -> Void = { _ in }) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelFixture.self]
        try await LocalModel.download(from: URL(string: "https://fixture.invalid/" + name)!, to: destination, bytes: count,
                                      digest: digest, config: config, report: report)
    }

    func testProgressAndVerifiedPrivateInstallationCanRepairTruncatedFile() async throws {
        let progress = OSAllocatedUnfairLock(initialState: [LocalModel.DownloadProgress]())
        try await install { event in progress.withLock { $0.append(event) } }
        let events = progress.withLock { $0 }
        XCTAssertEqual(events.first, .downloading(0))
        XCTAssertEqual(events.last, .verifying)
        XCTAssertTrue(events.contains(.downloading(100)), "\(events)")
        // URLSession may coalesce the entire fixture into one write. The
        // partial fixture below explicitly stops and checks progress at 50%.
        let percentages = events.compactMap { event -> Int? in
            if case .downloading(let value) = event { return value }
            return nil
        }
        XCTAssertEqual(percentages, Set(percentages).sorted())
        XCTAssertEqual(events.count, percentages.count + 1)
        XCTAssertLessThanOrEqual(events.count, 102)
        let mode = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        try Data([0]).write(to: destination)
        try await install()
        XCTAssertEqual(try Data(contentsOf: destination), ModelFixture.payload)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), ["test.gguf"])
    }

    func testCancelDuringTransferLeavesNoPartialFile() async throws {
        let half = XCTestExpectation(description: "Received the first half")
        let operation = Task {
            try await install("partial") { progress in
                if progress == .downloading(50) { half.fulfill() }
            }
        }
        let reached = await XCTWaiter.fulfillment(of: [half], timeout: 5)
        operation.cancel()
        XCTAssertEqual(reached, .completed)
        do { try await operation.value; XCTFail("Cancelled operation installed a file") }
        catch is CancellationError {} catch URLError.cancelled {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), [])
    }

    func testIncompleteServerErrorOversizeAndWrongDigestPreservePreviousInstall() async throws {
        try await install()
        let previous = Data("previous".utf8)
        try previous.write(to: destination)
        for failure in ["error", "disconnect", "size", "digest"] {
            do {
                try await install(failure, count: failure == "size" ? 128 : ModelFixture.payload.count,
                                  digest: failure == "digest" ? "incorrect" : ModelFixture.digest)
                XCTFail("Unexpected success for \(failure)")
            } catch {}
            XCTAssertEqual(try Data(contentsOf: destination), previous)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), ["test.gguf"])
        }
    }

    func testCancelAndLinkedDestinationsNeverReplaceAnotherFile() async throws {
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await install()
        }
        do { try await cancelled.value; XCTFail("Cancelled") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let other = folder.appendingPathComponent("untouched")
        try Data([1, 2, 3]).write(to: other)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: other)
        do { try await install(); XCTFail("Symlink") } catch CocoaError.fileWriteNoPermission {}
        XCTAssertEqual(try Data(contentsOf: other), Data([1, 2, 3]))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path), other.path)
    }
}
