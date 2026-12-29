import XCTest
@testable import AutospeakApp
@testable import AutospeakCore

@MainActor final class ModelRecoveryTests: XCTestCase {
    func testOnlyConfirmedInstallationAndVerificationResumeLocalSuggestions() async throws {
        var callbacks = 0
        let session = SettingsSession(config: .init(), page: .models, access: .init(accessibility: true, recording: true),
                                      local: .missing, models: [], localModelVerified: { callbacks += 1 })
        session.downloadModel { _ in throw URLError(.notConnectedToInternet) }
        await session.downloadTask?.value
        XCTAssertEqual(callbacks, 0)
        session.downloadModel { _ in }
        let cancelled = try XCTUnwrap(session.downloadTask)
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(callbacks, 0)
        XCTAssertEqual(session.local, .missing)
        session.downloadModel { _ in }
        await session.downloadTask?.value
        XCTAssertEqual(callbacks, 1)
        session.checkModel { }
        await session.downloadTask?.value
        XCTAssertEqual(callbacks, 2)
        session.checkModel { throw URLError(.cannotDecodeContentData) }
        await session.downloadTask?.value
        XCTAssertTrue(session.needsRepair)
        XCTAssertEqual(callbacks, 2)
        session.downloadModel { _ in }
        await session.downloadTask?.value
        XCTAssertFalse(session.needsRepair)
        XCTAssertEqual(callbacks, 3)
    }

    func testStaleOrFailedSignInDoesNotResumeSuggestions() async throws {
        var verified: [AutospeakConfig] = []
        var config = AutospeakConfig()
        config.provider = .claude
        let session = SettingsSession(config: config, page: .models, access: .init(accessibility: true, recording: true),
                                      local: .ready, models: [], signedIn: { verified.append($0) })
        session.checkSignIn(config) { _ in false }
        await session.loginTask?.value
        XCTAssertEqual(session.check, .unavailable)
        XCTAssertTrue(verified.isEmpty)
        session.checkSignIn(config) { _ in true }
        let stale = try XCTUnwrap(session.loginTask)
        session.resetCheck()
        await stale.value
        XCTAssertTrue(verified.isEmpty)
        XCTAssertEqual(session.check, .unchecked)
        session.checkSignIn(config) { _ in true }
        await session.loginTask?.value
        XCTAssertEqual(verified, [config])
        XCTAssertEqual(session.check, .signedIn)
    }
}
