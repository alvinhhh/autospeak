import AutospeakCore
import Foundation

/// A filesystem lookup on a disconnected volume can outlive its window.
/// Share only work in progress. Completed checks must never authorize a later save.
@MainActor final class ExecutableChecks {
  struct Tool: Hashable, Sendable {
    let provider: ReplyProvider
    let path: String?
  }

  enum Result: Equatable, Sendable {
    case found(URL), missing, timedOut

    var executable: URL? {
      if case .found(let url) = self { return url }
      return nil
    }

    func hint(for provider: ReplyProvider) -> String {
      if self == .timedOut { return "Check the drive connection or choose another file." }
      return "Install \(provider.title) or choose a trusted \(provider.command) executable."
    }
  }

  private final class Pending {
    var listeners = [UUID: AsyncStream<Result>.Continuation]()
    var timedOut = false

    func finish(_ result: Result) {
      for listener in listeners.values {
        listener.yield(result)
        listener.finish()
      }
      listeners.removeAll()
    }
  }

  typealias Resolver = @Sendable (ReplyProvider, String?) -> URL?
  static let shared = ExecutableChecks { $0.executable(custom: $1) }
  private let resolve: Resolver
  private let timeout: Duration
  private var running = [Tool: Pending]()

  init(timeout: Duration = .seconds(4), resolve: @escaping Resolver) {
    self.timeout = timeout
    self.resolve = resolve
  }

  func check(_ tool: Tool) async -> Result {
    guard !Task.isCancelled else { return .missing }
    let check: Pending
    if let existing = running[tool] {
      guard !existing.timedOut else { return .timedOut }
      check = existing
    } else {
      // Bound distinct custom paths too, leaving auto-detection available.
      guard tool.path == nil || running.count < 16 else { return .timedOut }
      check = Pending()
      running[tool] = check
      start(tool)
    }
    let id = UUID()
    let (stream, listener) = AsyncStream<Result>.makeStream()
    check.listeners[id] = listener
    defer { check.listeners[id] = nil }
    // Cancelling one listener doesn't cancel a check another window needs.
    for await result in stream { return result }
    return .missing
  }

  private func start(_ tool: Tool) {
    let deadline = Task {
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let check = running[tool] else { return }
      check.timedOut = true
      check.finish(.timedOut)
    }
    // Keep blocking calls off both the main thread and Swift's cooperative pool.
    DispatchQueue.global(qos: .userInitiated).async { [resolve] in
      let url = resolve(tool.provider, tool.path)
      Task { @MainActor in
        deadline.cancel()
        guard let check = self.running.removeValue(forKey: tool), !check.timedOut else { return }
        check.finish(url.map(Result.found) ?? .missing)
      }
    }
  }
}
