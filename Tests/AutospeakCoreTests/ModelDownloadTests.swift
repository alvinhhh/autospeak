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
        var data = Self.payload
        if url.lastPathComponent == "corrupt" { data[0] ^= 1 }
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
    private var staging: URL { folder.appendingPathComponent("Models/.autospeak-test.gguf.partial") }
    private func installedFileNumber(at url: URL? = nil) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: (url ?? destination).path)
        return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
    }
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    private func install(_ name: String = "model", count: Int = ModelFixture.payload.count, digest: String = ModelFixture.digest,
                         report: @escaping @Sendable (LocalModel.DownloadProgress) -> Void = { _ in },
                         beforeCommit: @Sendable () throws -> Void = {}) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelFixture.self]
        try await LocalModel.download(from: URL(string: "https://fixture.invalid/" + name)!, to: destination, bytes: count,
                                      digest: digest, config: config, beforeCommit: beforeCommit, report: report)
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

    func testConcurrentRetryIsRejectedAndCancellationReleasesLock() async throws {
        try await install()
        let original = try installedFileNumber()
        let half = XCTestExpectation(description: "Repair still downloading")
        let repair = Task {
            try await install("partial") { progress in
                if progress == .downloading(50) { half.fulfill() }
            }
        }
        defer { repair.cancel() }
        let reached = await XCTWaiter.fulfillment(of: [half], timeout: 5)
        XCTAssertEqual(reached, .completed)
        do { try await install(); XCTFail("Concurrent download started") }
        catch URLError.resourceUnavailable {}
        repair.cancel()
        do { try await repair.value; XCTFail("Cancelled repair succeeded") }
        catch is CancellationError {} catch URLError.cancelled {}
        XCTAssertEqual(try installedFileNumber(), original)
        XCTAssertEqual(try Data(contentsOf: destination), ModelFixture.payload)
        try await install()
    }

    func testCancelAtVerificationCleansStagingAndKeepsVerifiedFile() async throws {
        try await install()
        let original = try installedFileNumber()
        let repair = Task {
            try await install { event in
                if event == .verifying { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { try await repair.value; XCTFail("Cancelled repair succeeded") } catch is CancellationError {}
        XCTAssertEqual(try installedFileNumber(), original)
        XCTAssertEqual(try Data(contentsOf: destination), ModelFixture.payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testCancellationAfterChecksumNeverPublishesTheStagedModel() async throws {
        for repair in [false, true] {
            let original = repair ? try installedFileNumber() : nil
            let transfer = Task {
                try await install(beforeCommit: {
                    XCTAssertEqual(try Data(contentsOf: self.staging), ModelFixture.payload)
                    withUnsafeCurrentTask { $0?.cancel() }
                })
            }
            do { try await transfer.value; XCTFail("Published a cancelled download") } catch is CancellationError {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
            if let original {
                XCTAssertEqual(try installedFileNumber(), original)
                XCTAssertEqual(try Data(contentsOf: destination), ModelFixture.payload)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            }
            try await install()
        }
    }

    func testInterruptedStagingIsCleanedWithoutRemovingOtherFiles() async throws {
        try await install()
        let original = try installedFileNumber()
        let unrelated = folder.appendingPathComponent("Models/other.partial")
        try Data([1]).write(to: staging)
        try Data([2]).write(to: unrelated)
        do { try await install("disconnect"); XCTFail("Disconnected transfer succeeded") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([2]))
        XCTAssertEqual(try installedFileNumber(), original)
        try await install()
    }

    func testRepairPreservesModelReplacedDuringDownload() async throws {
        try await install()
        let replacement = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        do {
            try await install { event in
                guard event == .verifying else { return }
                do {
                    try ModelFixture.payload.write(to: self.destination, options: .atomic)
                    let number = try self.installedFileNumber()
                    replacement.withLock { $0 = number }
                } catch { XCTFail("Could not replace fixture: \(error)") }
            }
            XCTFail("Overwrote a newer install")
        } catch URLError.resourceUnavailable {}
        XCTAssertEqual(try installedFileNumber(), try XCTUnwrap(replacement.withLock { $0 }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testRenamedDirectoryCannotRedirectTransferOrPublishIntoOldDirectory() async throws {
        try await install()
        let models = destination.deletingLastPathComponent()
        let moved = folder.appendingPathComponent("moved", isDirectory: true)
        let oldModel = moved.appendingPathComponent(destination.lastPathComponent)
        let original = try installedFileNumber()
        do {
            try await install { event in
                guard event == .downloading(0) else { return }
                do {
                    try FileManager.default.moveItem(at: models, to: moved)
                    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: false)
                    try Data([9]).write(to: self.destination)
                } catch { XCTFail("Could not swap directories: \(error)") }
            }
            XCTFail("Published after directory replacement")
        } catch URLError.resourceUnavailable {}
        for directory in [models, moved] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [destination.lastPathComponent])
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data([9]))
        XCTAssertEqual(try installedFileNumber(at: oldModel), original)
    }

    func testWritableDirectoryBeforeCommitBlocksRepairAndExistingInstall() async throws {
        try await install()
        let original = try installedFileNumber()
        let bytes = ModelFixture.payload.count
        XCTAssertTrue(LocalModel.isInstalled(at: destination, bytes: bytes))
        try LocalModel.checkInstallation(at: destination, bytes: bytes, digest: ModelFixture.digest)
        for directory in [destination.deletingLastPathComponent(), folder] {
            do {
                try await install(beforeCommit: {
                    try FileManager.default.setAttributes([.posixPermissions: 0o720], ofItemAtPath: directory.path)
                })
                XCTFail("Published after directory became group writable")
            } catch CocoaError.fileWriteNoPermission {}
            XCTAssertEqual(try installedFileNumber(), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
            XCTAssertFalse(LocalModel.isInstalled(at: destination, bytes: bytes))
            XCTAssertThrowsError(try LocalModel.checkInstallation(at: destination, bytes: bytes, digest: ModelFixture.digest))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
    }

    func testSymlinkedModelsDirectoryBlocksExistingInstallAndDownload() async throws {
        try await install()
        let models = destination.deletingLastPathComponent()
        let moved = folder.appendingPathComponent("moved", isDirectory: true)
        let original = try installedFileNumber()
        try FileManager.default.moveItem(at: models, to: moved)
        try FileManager.default.createSymbolicLink(at: models, withDestinationURL: moved)
        XCTAssertEqual(try installedFileNumber(), original)
        XCTAssertFalse(LocalModel.isInstalled(at: destination, bytes: ModelFixture.payload.count))
        XCTAssertThrowsError(try LocalModel.checkInstallation(at: destination, bytes: ModelFixture.payload.count,
                                                              digest: ModelFixture.digest))
        do { try await install(); XCTFail("Downloaded through a symlink") }
        catch CocoaError.fileWriteNoPermission {}
        XCTAssertEqual(try installedFileNumber(), original)
    }

    func testStagingCollisionBeforeTransferDoesNotRemoveUnrelatedEntry() async throws {
        do {
            try await install { event in
                guard event == .downloading(0) else { return }
                do { try Data([7]).write(to: self.staging, options: .atomic) }
                catch { XCTFail("Could not create unrelated file: \(error)") }
            }
            XCTFail("Installed despite staging collision")
        } catch URLError.resourceUnavailable {}
        XCTAssertEqual(try Data(contentsOf: staging), Data([7]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testVerificationDoesNotPublishOrDeleteReplacementWithMatchingDigest() async throws {
        try await install()
        let original = try installedFileNumber()
        do {
            try await install(beforeCommit: {
                try ModelFixture.payload.write(to: self.staging, options: .atomic)
            })
            XCTFail("Published a different file")
        } catch URLError.resourceUnavailable {}
        XCTAssertEqual(try Data(contentsOf: staging), ModelFixture.payload)
        XCTAssertEqual(try installedFileNumber(), original)
    }

    func testLateInstallWinsAfterLastDestinationCheckForNewDownloadAndRepair() async throws {
        // The first collision leaves a valid model for the repair case.
        for _ in 0..<2 {
            let replacement = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
            do {
                try await install(beforeCommit: {
                    try ModelFixture.payload.write(to: self.destination, options: .atomic)
                    let number = try self.installedFileNumber()
                    replacement.withLock { $0 = number }
                })
                XCTFail("Overwrote a concurrent install")
            } catch URLError.resourceUnavailable {}
            XCTAssertEqual(try installedFileNumber(), try XCTUnwrap(replacement.withLock { $0 }))
            XCTAssertEqual(try Data(contentsOf: destination), ModelFixture.payload)
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        }
    }

    func testIncompleteServerErrorOversizeAndWrongDigestPreservePreviousInstall() async throws {
        try await install()
        let original = try installedFileNumber()
        for failure in ["error", "disconnect", "size", "digest", "corrupt"] {
            do {
                try await install(failure, count: failure == "size" ? 128 : ModelFixture.payload.count,
                                  digest: failure == "digest" ? "incorrect" : ModelFixture.digest)
                XCTFail("Unexpected success for \(failure)")
            } catch {
                if failure == "digest" || failure == "corrupt" {
                    XCTAssertEqual((error as? URLError)?.code, .cannotDecodeContentData)
                }
            }
            XCTAssertEqual(try installedFileNumber(), original)
            XCTAssertEqual(try Data(contentsOf: destination), ModelFixture.payload)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), ["test.gguf"])
        }
    }

    func testLinkedStagingCannotRemoveOrPublishAnotherFile() async throws {
        try await install()
        let original = try installedFileNumber()
        let other = folder.appendingPathComponent("untouched")
        try ModelFixture.payload.write(to: other)
        try FileManager.default.linkItem(at: other, to: staging)
        do { try await install(); XCTFail("Removed linked staging file") }
        catch CocoaError.fileWriteNoPermission {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertThrowsError(try LocalModel.verify(staging, bytes: ModelFixture.payload.count, digest: ModelFixture.digest))
        XCTAssertEqual(try installedFileNumber(), original)
        XCTAssertEqual(try Data(contentsOf: other), ModelFixture.payload)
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
