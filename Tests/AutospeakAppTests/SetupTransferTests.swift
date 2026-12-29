import AutospeakCore
import Combine
import XCTest
@testable import AutospeakApp

@MainActor final class SetupTransferTests: XCTestCase {
  @MainActor private final class Transfer {
    var requests = 0
    var report: (@Sendable (LocalModel.DownloadProgress) -> Void)?
    private var pending: CheckedContinuation<Void, Error>?
    private var started: CheckedContinuation<Void, Never>?

    func install(_ report: @escaping @Sendable (LocalModel.DownloadProgress) -> Void) async throws {
      requests += 1
      self.report = report
      try await withCheckedThrowingContinuation { continuation in
        pending = continuation
        started?.resume()
        started = nil
      }
      try Task.checkCancellation()
    }

    func waitUntilStarted() async {
      guard pending == nil else { return }
      await withCheckedContinuation { started = $0 }
    }

    func finish(throwing error: Error? = nil) {
      let continuation = pending
      pending = nil
      if let error { continuation?.resume(throwing: error) }
      else { continuation?.resume() }
    }
  }

  @MainActor private final class Setup {
    let initial: AutospeakConfig
    var config: AutospeakConfig
    let session: SettingsSession
    let selection: CLISelection
    var guide: SetupGuide?
    var closes = 0
    var saves = 0

    init() {
      var config = AutospeakConfig(isEnabled: false, enabledApps: [.instagram])
      config.provider = .claude
      config.providerModel = "opus"
      config.usesLocalModel = true
      config.conversation.automaticSuggestions = false
      config.conversation.prepareRecentReplies = false
      initial = config
      self.config = config
      session = SettingsSession(config: config, page: .setup,
        access: .init(accessibility: true, recording: true), local: .missing, models: [],
        requestAccessibility: { XCTFail("Unexpected permission request") },
        requestRecording: { XCTFail("Unexpected permission request") })
      session.selection.model = "pending-model"
      selection = session.selection
    }

    func open(_ purpose: SetupGuide.Purpose = .edit) {
      guide = SetupGuide(config: config, session: session, purpose: purpose, skipWelcome: true,
        appURL: nil, resolve: { _, _ in XCTFail("Unexpected provider lookup"); return nil },
        openURL: { _ in XCTFail("Unexpected settings link"); return false },
        onFinish: { [weak self] in self?.config = $0; self?.saves += 1 },
        onClose: { [weak self] in self?.closes += 1 })
    }

    func close() {
      let released = { [weak guide] in guide == nil }
      guide?.onClose()
      guide = nil
      XCTAssertTrue(released(), "The closed guide must not own the transfer")
    }

    func assertUnchanged(file: StaticString = #filePath, line: UInt = #line) {
      XCTAssertEqual(config, initial, file: file, line: line)
      XCTAssertEqual(config.provider, .claude, file: file, line: line)
      XCTAssertFalse(config.isEnabled, file: file, line: line)
      XCTAssertEqual(session.selection, selection, file: file, line: line)
      XCTAssertEqual(saves, 0, file: file, line: line)
    }
  }

  private func report(_ progress: LocalModel.DownloadProgress, from transfer: Transfer,
                      to session: SettingsSession) async {
    let observed = expectation(description: "Transfer progress delivered")
    let subscription = session.$downloadProgress.dropFirst().first().sink { value in
      switch (progress, value) {
      case (.downloading(let expected), .some(.downloading(let actual))):
        XCTAssertEqual(actual, expected)
      case (.verifying, .some(.verifying)): break
      default: XCTFail("Unexpected transfer progress")
      }
      observed.fulfill()
    }
    transfer.report?(progress)
    let result = await XCTWaiter.fulfillment(of: [observed], timeout: 2)
    XCTAssertEqual(result, .completed)
    withExtendedLifetime(subscription) {}
  }

  func testCloseAndReopenRetainsActiveTransferThroughVerifiedCompletion() async throws {
    for purpose in [SetupGuide.Purpose.firstRun, .edit] {
      let setup = Setup()
      let transfer = Transfer()
      setup.open(purpose)
      setup.session.downloadModel { try await transfer.install($0) }
      let task = try XCTUnwrap(setup.session.downloadTask)
      await transfer.waitUntilStarted()
      await report(.downloading(37), from: transfer, to: setup.session)

      setup.close()
      XCTAssertFalse(task.isCancelled)
      XCTAssertNotNil(setup.session.downloadTask)
      XCTAssertFalse(setup.session.modelVerified)
      setup.assertUnchanged()
      setup.open(purpose)
      XCTAssertTrue(setup.guide?.session === setup.session)
      if case .downloading(let percent) = setup.session.downloadProgress { XCTAssertEqual(percent, 37) }
      else { XCTFail("Reopening lost transfer progress") }
      XCTAssertEqual(setup.guide?.stage, .model)
      XCTAssertEqual(setup.guide?.canContinue, false)
      setup.guide?.advance()
      XCTAssertEqual(setup.guide?.stage, .model)
      setup.session.downloadModel { _ in XCTFail("Reopening duplicated the download") }
      setup.assertUnchanged()

      await report(.verifying, from: transfer, to: setup.session)
      setup.close()
      setup.open(purpose)
      if case .verifying = setup.session.downloadProgress {} else { XCTFail("Verification was lost") }
      XCTAssertEqual(setup.guide?.canContinue, false)
      XCTAssertFalse(setup.session.modelVerified)
      transfer.finish()
      await task.value

      XCTAssertEqual(transfer.requests, 1)
      XCTAssertEqual(setup.closes, 2)
      XCTAssertEqual(setup.session.local, .ready)
      XCTAssertTrue(setup.session.modelVerified)
      XCTAssertFalse(setup.session.needsRepair)
      XCTAssertNil(setup.session.downloadTask)
      XCTAssertNil(setup.session.downloadProgress)
      XCTAssertNil(setup.session.downloadIssue)
      setup.assertUnchanged()
      setup.session.downloadModel { _ in XCTFail("A verified model must not download again") }
      XCTAssertNil(setup.session.downloadTask)

      setup.guide?.advance()
      XCTAssertEqual(setup.guide?.stage, .apps)
      setup.assertUnchanged()
      setup.guide?.advance()
      setup.guide?.advance()
      var expected = setup.initial
      if purpose == .firstRun { expected.isEnabled = true }
      XCTAssertEqual(setup.config, expected)
      XCTAssertEqual(setup.saves, 1)
    }
  }

  func testClosedTransferCancellationAndFailedRetriesDoNotChangePausedProfile() async throws {
    let setup = Setup()
    let cancelled = Transfer()
    setup.open()
    setup.session.downloadModel { try await cancelled.install($0) }
    let task = try XCTUnwrap(setup.session.downloadTask)
    await cancelled.waitUntilStarted()
    setup.close()
    task.cancel()
    cancelled.finish()
    await task.value
    setup.open()
    XCTAssertEqual(cancelled.requests, 1)
    XCTAssertEqual(setup.session.local, .missing)
    XCTAssertFalse(setup.session.modelVerified)
    XCTAssertNil(setup.session.downloadTask)
    XCTAssertNil(setup.session.downloadProgress)
    XCTAssertNil(setup.session.downloadIssue)
    setup.assertUnchanged()

    for error in [URLError(.notConnectedToInternet), URLError(.cannotDecodeContentData)] {
      let retry = Transfer()
      setup.session.downloadModel { try await retry.install($0) }
      let retryTask = try XCTUnwrap(setup.session.downloadTask)
      await retry.waitUntilStarted()
      XCTAssertNil(setup.session.downloadIssue)
      setup.session.downloadModel { _ in XCTFail("Duplicate retry") }
      setup.close()
      retry.finish(throwing: error)
      await retryTask.value
      setup.open()
      XCTAssertEqual(retry.requests, 1)
      XCTAssertEqual(setup.session.local, .missing)
      XCTAssertFalse(setup.session.modelVerified)
      XCTAssertNil(setup.session.downloadTask)
      XCTAssertNil(setup.session.downloadProgress)
      XCTAssertNotNil(setup.session.downloadIssue)
      XCTAssertEqual(setup.guide?.canContinue, false)
      setup.assertUnchanged()
    }

    let final = Transfer()
    setup.session.downloadModel { try await final.install($0) }
    let finalTask = try XCTUnwrap(setup.session.downloadTask)
    await final.waitUntilStarted()
    XCTAssertNil(setup.session.downloadIssue)
    await report(.verifying, from: final, to: setup.session)
    setup.close()
    final.finish()
    await finalTask.value
    setup.open()
    XCTAssertEqual(final.requests, 1)
    XCTAssertEqual(setup.session.local, .ready)
    XCTAssertTrue(setup.session.modelVerified)
    XCTAssertNil(setup.session.downloadTask)
    XCTAssertNil(setup.session.downloadProgress)
    XCTAssertNil(setup.session.downloadIssue)
    XCTAssertEqual(setup.guide?.canContinue, true)
    setup.assertUnchanged()
    setup.guide?.advance()
    setup.guide?.advance()
    XCTAssertEqual(setup.config, setup.initial)
    XCTAssertEqual(setup.saves, 1)
  }
}
