import CryptoKit
import Foundation
import os
import XCTest
@testable import AutospeakCore

private enum RetryBytes {
    static let payload = Data((0..<32_768).map { UInt8(truncatingIfNeeded: $0 + $0 / 251) })
    static let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    static let offset = 8_192
    static let range = "bytes \(offset)-\(payload.count - 1)/\(payload.count)"
    static let suffix = Data(payload.dropFirst(offset))
}

private struct RetryReply: Sendable {
    var status = 200
    var range: String? = nil
    var body: Data
    var error: URLError.Code? = nil
    var received = 0
    var holdOpen = false
    var redirectScheme: String?

    static func interrupted(_ error: URLError.Code, count: Int = RetryBytes.offset) -> Self {
        Self(body: Data(RetryBytes.payload.prefix(count)), error: error, received: count)
    }
}

private final class RetryProtocol: URLProtocol, @unchecked Sendable {
    static let cases = OSAllocatedUnfairLock(initialState: [String: RetryCase]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let key = request.url?.lastPathComponent,
              let fixture = Self.cases.withLock({ $0[key] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        fixture.respond(to: self)
    }
    override func stopLoading() {}
}

private final class RetryCase: @unchecked Sendable {
    private struct State {
        var requests = [URLRequest]()
        var events = [LocalModel.DownloadProgress]()
        var pending: (percent: Int, fail: @Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "ModelTransferRetryTests.\(UUID().uuidString)")
    private let replies: [RetryReply]
    private let key = UUID().uuidString
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var destination: URL { folder.appendingPathComponent("Models/model.gguf") }
    var requests: [URLRequest] { state.withLock { $0.requests } }
    var events: [LocalModel.DownloadProgress] { state.withLock { $0.events } }
    private(set) var previousFileNumber: NSNumber?

    init(_ replies: [RetryReply], preservingInstall: Bool = false) throws {
        self.replies = replies
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        if preservingInstall {
            try RetryBytes.payload.write(to: destination)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            previousFileNumber = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: destination.path)[.systemFileNumber] as? NSNumber)
        }
        RetryProtocol.cases.withLock { $0[key] = self }
    }

    func cleanUp() {
        _ = RetryProtocol.cases.withLock { $0.removeValue(forKey: key) }
        state.withLock { $0.pending = nil }
        try? FileManager.default.removeItem(at: folder)
    }

    func download(onProgress: @escaping @Sendable (LocalModel.DownloadProgress) -> Void = { _ in }) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RetryProtocol.self]
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        try await LocalModel.download(from: URL(string: "https://retry.invalid/\(key)")!, to: destination,
                                      bytes: RetryBytes.payload.count, digest: RetryBytes.digest, config: config) { event in
            let fail = self.state.withLock { state -> (@Sendable () -> Void)? in
                state.events.append(event)
                guard case .downloading(let percent) = event,
                      let pending = state.pending, percent >= pending.percent else { return nil }
                state.pending = nil
                return pending.fail
            }
            onProgress(event)
            fail?()
        }
    }

    func respond(to protocolInstance: RetryProtocol) {
        let index = state.withLock { state in
            state.requests.append(protocolInstance.request)
            return state.requests.count - 1
        }
        queue.async {
            guard self.replies.indices.contains(index) else {
                protocolInstance.client?.urlProtocol(protocolInstance, didFailWithError: URLError(.badServerResponse))
                return
            }
            let reply = self.replies[index]
            if let scheme = reply.redirectScheme {
                let url = URL(string: "\(scheme)://mirror.invalid/\(self.key)")!
                let response = HTTPURLResponse(url: protocolInstance.request.url!, statusCode: 302,
                                               httpVersion: "HTTP/1.1", headerFields: ["Location": url.absoluteString])!
                protocolInstance.client?.urlProtocol(protocolInstance, wasRedirectedTo: URLRequest(url: url),
                                                     redirectResponse: response)
                return
            }
            let fail: @Sendable () -> Void = {
                self.queue.async {
                    protocolInstance.client?.urlProtocol(protocolInstance, didFailWithError: URLError(reply.error!))
                }
            }
            // Fail only after the delegate reports the bytes, without sleeps or races
            // between URLSession's data callbacks and completion callback.
            if reply.error != nil, !reply.body.isEmpty {
                self.state.withLock { $0.pending = (100 * reply.received / RetryBytes.payload.count, fail) }
            }
            let length = reply.status == 206 ? RetryBytes.suffix.count : RetryBytes.payload.count
            var headers = ["Content-Length": "\(length)"]
            if let range = reply.range { headers["Content-Range"] = range }
            let response = HTTPURLResponse(url: protocolInstance.request.url!, statusCode: reply.status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            protocolInstance.client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
            for start in stride(from: 0, to: reply.body.count, by: 1_024) {
                protocolInstance.client?.urlProtocol(protocolInstance,
                    didLoad: Data(reply.body[start..<min(start + 1_024, reply.body.count)]))
            }
            if reply.holdOpen { return }
            if reply.error == nil { protocolInstance.client?.urlProtocolDidFinishLoading(protocolInstance) }
            else if reply.body.isEmpty { fail() }
        }
    }
}

final class ModelTransferRetryTests: XCTestCase, @unchecked Sendable {
    private func assertTransfer(_ fixture: RetryCase, attempts: Int, verifications: Int,
                                file: StaticString = #filePath, line: UInt = #line) {
        let requests = fixture.requests
        XCTAssertEqual(requests.count, attempts, file: file, line: line)
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Range"), file: file, line: line)
        if requests.count > 1 {
            XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Range"), "bytes=\(RetryBytes.offset)-", file: file, line: line)
            XCTAssertEqual(requests[1].url, requests[0].url, file: file, line: line)
        }
        let events = fixture.events
        let percentages = events.compactMap { event -> Int? in
            if case .downloading(let value) = event { return value }
            return nil
        }
        XCTAssertEqual(events.first, .downloading(0), file: file, line: line)
        XCTAssertEqual(percentages, percentages.sorted(), file: file, line: line)
        XCTAssertTrue(percentages.allSatisfy { (0...100).contains($0) }, file: file, line: line)
        XCTAssertEqual(events.filter { $0 == .verifying }.count, verifications, file: file, line: line)
        if verifications == 1 { XCTAssertEqual(events.last, .verifying, file: file, line: line) }
        if attempts > 1 { XCTAssertTrue(events.contains(.downloading(25)), file: file, line: line) }
    }

    private func assertContents(_ fixture: RetryCase, installed: Bool,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.deletingLastPathComponent().path),
                       installed ? ["model.gguf"] : [], file: file, line: line)
        if installed {
            XCTAssertEqual(try Data(contentsOf: fixture.destination), RetryBytes.payload, file: file, line: line)
            XCTAssertTrue(LocalModel.isInstalled(at: fixture.destination, bytes: RetryBytes.payload.count), file: file, line: line)
        }
        if let original = fixture.previousFileNumber {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fixture.destination.path)[.systemFileNumber] as? NSNumber,
                           original, file: file, line: line)
        }
    }

    private func expectFailure(_ fixture: RetryCase, attempts: Int = 2, verifications: Int = 0,
                               code: URLError.Code? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
        do { try await fixture.download(); XCTFail("Invalid transfer installed a model", file: file, line: line) }
        catch {
            if let code { XCTAssertEqual((error as? URLError)?.code, code, file: file, line: line) }
        }
        assertTransfer(fixture, attempts: attempts, verifications: verifications, file: file, line: line)
        try assertContents(fixture, installed: fixture.previousFileNumber != nil, file: file, line: line)
    }

    func testPartialConnectionLossAndTimeoutResumeWithExactRangeOnce() async throws {
        for code in [URLError.Code.networkConnectionLost, .timedOut] {
            let fixture = try RetryCase([.interrupted(code),
                RetryReply(status: 206, range: RetryBytes.range, body: RetryBytes.suffix)])
            defer { fixture.cleanUp() }
            try await fixture.download()
            assertTransfer(fixture, attempts: 2, verifications: 1)
            XCTAssertTrue(fixture.events.contains(.downloading(100)))
            try assertContents(fixture, installed: true)
        }
    }

    func testIgnoredRangeReplacesPartialWithFull200Once() async throws {
        let fixture = try RetryCase([.interrupted(.networkConnectionLost), RetryReply(body: RetryBytes.payload)])
        defer { fixture.cleanUp() }
        try await fixture.download()
        assertTransfer(fixture, attempts: 2, verifications: 1)
        XCTAssertTrue(fixture.events.contains(.downloading(100)))
        try assertContents(fixture, installed: true)
    }

    func testConnectionLossAfterLastByteStillVerifiesFullAndResumedDownloads() async throws {
        let total = RetryBytes.payload.count
        for code in [URLError.Code.networkConnectionLost, .timedOut] {
            let full = RetryReply.interrupted(code, count: total)
            let resumed = RetryReply(status: 206, range: RetryBytes.range, body: RetryBytes.suffix,
                                     error: code, received: total)
            for responses in [[full], [.interrupted(code), resumed], [.interrupted(code), full]] {
                let fixture = try RetryCase(responses)
                defer { fixture.cleanUp() }
                try await fixture.download()
                assertTransfer(fixture, attempts: responses.count, verifications: 1)
                XCTAssertEqual(fixture.events.filter { $0 == .downloading(100) }.count, 1)
                try assertContents(fixture, installed: true)
            }
        }
    }

    func testCorruptFinalByteWithTimeoutCannotReplaceInstalledModel() async throws {
        var corrupt = RetryBytes.suffix
        corrupt[corrupt.count - 1] ^= 1
        let fixture = try RetryCase([.interrupted(.networkConnectionLost),
            RetryReply(status: 206, range: RetryBytes.range, body: corrupt, error: .timedOut,
                       received: RetryBytes.payload.count)], preservingInstall: true)
        defer { fixture.cleanUp() }
        try await expectFailure(fixture, verifications: 1, code: .cannotDecodeContentData)
    }

    func testOtherFailuresAfterFinalByteCannotReplaceInstalledModel() async throws {
        for code in [URLError.Code.cancelled, .secureConnectionFailed, .badServerResponse] {
            let fixture = try RetryCase([.interrupted(code, count: RetryBytes.payload.count)], preservingInstall: true)
            defer { fixture.cleanUp() }
            try await expectFailure(fixture, attempts: 1, code: code)
            XCTAssertTrue(fixture.events.contains(.downloading(100)))
        }
    }

    func testResumeHeadersSurviveHTTPSRedirectButNoRequestUsesHTTP() async throws {
        for scheme in ["https", "http"] {
            let fixture = try RetryCase([.interrupted(.networkConnectionLost),
                RetryReply(status: 302, body: Data(), redirectScheme: scheme),
                RetryReply(status: 206, range: RetryBytes.range, body: RetryBytes.suffix)])
            defer { fixture.cleanUp() }
            if scheme == "https" {
                try await fixture.download()
                assertTransfer(fixture, attempts: 3, verifications: 1)
                let last = try XCTUnwrap(fixture.requests.last)
                XCTAssertEqual(last.url?.host, "mirror.invalid")
                XCTAssertEqual(last.value(forHTTPHeaderField: "Range"), "bytes=\(RetryBytes.offset)-")
                XCTAssertEqual(last.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
                try assertContents(fixture, installed: true)
            } else {
                try await expectFailure(fixture, code: .badServerResponse)
                XCTAssertTrue(fixture.requests.allSatisfy { $0.url?.scheme == "https" })
            }
        }
    }

    func testCancellationDuringEitherKindOfRetryPreservesOriginalAndReleasesDirectoryLock() async throws {
        let half = RetryBytes.payload.count / 2
        for second in [
            RetryReply(status: 206, range: RetryBytes.range, body: Data(RetryBytes.payload[RetryBytes.offset..<half]), holdOpen: true),
            RetryReply(body: Data(RetryBytes.payload.prefix(half)), holdOpen: true)
        ] {
            let fixture = try RetryCase([.interrupted(.timedOut), second], preservingInstall: true)
            defer { fixture.cleanUp() }
            let reached = XCTestExpectation(description: "Received half the model on retry")
            let task = Task {
                try await fixture.download { if $0 == .downloading(50) { reached.fulfill() } }
            }
            let result = await XCTWaiter.fulfillment(of: [reached], timeout: 5)
            task.cancel()
            XCTAssertEqual(result, .completed)
            do { try await task.value; XCTFail("Canceled retry installed the model") }
            catch is CancellationError {} catch URLError.cancelled {}
            assertTransfer(fixture, attempts: 2, verifications: 0)
            try assertContents(fixture, installed: true)
            let fd = open(fixture.destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
            guard fd >= 0 else { return XCTFail("Cannot open the model directory") }
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        }
    }

    func testFailedFullRestartDoesNotReplaceInstalledModel() async throws {
        var corrupt = RetryBytes.payload
        corrupt[0] ^= 1
        for reply in [RetryReply(body: corrupt), .interrupted(.networkConnectionLost, count: RetryBytes.payload.count / 2)] {
            let fixture = try RetryCase([.interrupted(.timedOut), reply], preservingInstall: true)
            defer { fixture.cleanUp() }
            try await expectFailure(fixture, verifications: reply.error == nil ? 1 : 0,
                                    code: reply.error ?? .cannotDecodeContentData)
        }
    }

    func testInvalidContentRangesPreserveEarlierInstall() async throws {
        let offset = RetryBytes.offset, last = RetryBytes.payload.count - 1, count = RetryBytes.payload.count
        let ranges: [String?] = [nil, "bytes \(offset - 1)-\(last)/\(count)", "bytes \(offset + 1)-\(last)/\(count)",
                                 "bytes \(offset)-\(last - 1)/\(count)", "bytes \(offset)-\(last)/\(count + 1)"]
        for range in ranges {
            let fixture = try RetryCase([.interrupted(.networkConnectionLost),
                RetryReply(status: 206, range: range, body: RetryBytes.suffix)], preservingInstall: true)
            defer { fixture.cleanUp() }
            try await expectFailure(fixture)
        }
    }

    func testCorruptResumedSuffixFailsVerificationAndPreservesEarlierInstall() async throws {
        var corrupt = RetryBytes.suffix
        corrupt[corrupt.count / 2] ^= 1
        let fixture = try RetryCase([.interrupted(.timedOut),
            RetryReply(status: 206, range: RetryBytes.range, body: corrupt)], preservingInstall: true)
        defer { fixture.cleanUp() }
        try await expectFailure(fixture, verifications: 1, code: .cannotDecodeContentData)
    }

    func testSecondDisconnectNeverMakesThirdAttemptAndPreservesEarlierInstall() async throws {
        for code in [URLError.Code.networkConnectionLost, .timedOut] {
            let received = RetryBytes.offset * 2
            let fixture = try RetryCase([.interrupted(.networkConnectionLost),
                RetryReply(status: 206, range: RetryBytes.range,
                           body: Data(RetryBytes.suffix.prefix(RetryBytes.offset)), error: code, received: received)],
                                       preservingInstall: true)
            defer { fixture.cleanUp() }
            try await expectFailure(fixture, code: code)
            XCTAssertTrue(fixture.events.contains(.downloading(50)))
        }
    }

    func testZeroByteFailuresDoNotRetryOrLeaveRemnants() async throws {
        for code in [URLError.Code.networkConnectionLost, .timedOut] {
            for preservingInstall in [false, true] {
                let fixture = try RetryCase([.interrupted(code, count: 0)], preservingInstall: preservingInstall)
                defer { fixture.cleanUp() }
                try await expectFailure(fixture, attempts: 1, code: code)
            }
        }
    }

    func testOtherPartialErrorsDoNotRetryAndPreserveEarlierInstall() async throws {
        for code in [URLError.Code.cancelled, .cannotConnectToHost] {
            let fixture = try RetryCase([.interrupted(code)], preservingInstall: true)
            defer { fixture.cleanUp() }
            try await expectFailure(fixture, attempts: 1, code: code)
            XCTAssertTrue(fixture.events.contains(.downloading(25)))
        }
    }
}
