import AppKit
import AutospeakCore

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--simulate-render", args.count == 2 {
  let directory = URL(fileURLWithPath: args[1], isDirectory: true)
  // Keep the app entry point synchronous. Only the visual check needs an async task.
  Task { @MainActor in
    do {
      try await VisualSimulationHarness.run(directory)
      exit(0)
    } catch {
      FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
      exit(1)
    }
  }
  dispatchMain()
} else if args.isEmpty || args == ["--simulate-live"] || args == ["--request-permissions"]
            || args == ["--settings"] || args == ["--simulate-live", "--settings"] {
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  let controller = MenuBarController(
    mock: args.contains("--simulate-live") ? MockSuggestionBackend() : nil,
    requestPermissionsOnLaunch: args == ["--request-permissions"]
  )
  app.delegate = controller
  if args.contains("--settings") { controller.openSettings() }
  withExtendedLifetime(controller) { app.run() }
} else {
  FileHandle.standardError.write(
    Data("Usage: AutospeakApp [[--simulate-live] [--settings] | --request-permissions | --simulate-render DIRECTORY]\n".utf8))
  exit(2)
}
