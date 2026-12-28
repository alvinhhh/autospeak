import AppKit
import ApplicationServices

enum PermissionReset {
  // Settings can still show an enabled row for an older signing identity.
  // Never reset a whole service, other apps, or an app supplied by the caller.
  static func arguments(for permission: MacPermission, bundle: String?) -> [String]? {
    guard bundle == InstallGuide.identifier else { return nil }
    let service = permission == .screen ? "ScreenCapture" : "Accessibility"
    return ["reset", service, InstallGuide.identifier]
  }

  static func run(_ permission: MacPermission) async -> Bool {
    guard Bundle.main.bundleURL.pathExtension == "app",
          let arguments = arguments(for: permission, bundle: Bundle.main.bundleIdentifier),
          !(permission == .screen ? CGPreflightScreenCaptureAccess() : AXIsProcessTrusted()) else { return false }
    let command = Process()
    command.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
    command.arguments = arguments
    command.standardInput = FileHandle.nullDevice
    command.standardOutput = FileHandle.nullDevice
    command.standardError = FileHandle.nullDevice
    do {
      try command.run()
      let deadline = ContinuousClock.now + .seconds(10)
      while command.isRunning {
        guard ContinuousClock.now < deadline else { command.terminate(); return false }
        try await Task.sleep(for: .milliseconds(60))
      }
      return command.terminationReason == .exit && command.terminationStatus == 0
    } catch {
      if command.isRunning { command.terminate() }
      return false
    }
  }
}
