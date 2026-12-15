import AppKit
import AutospeakCore

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--simulate-render", args.count == 2 {
  do {
    try await VisualSimulationHarness.run(URL(fileURLWithPath: args[1], isDirectory: true))
  } catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
  }
} else if args.isEmpty || args == ["--simulate-live"] || args == ["--request-permissions"]
            || args == ["--settings"] || args == ["--simulate-live", "--settings"] {
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  let controller = MenuBarController(
    mock: args.contains("--simulate-live") ? MockSuggestionBackend() : nil,
    requestPermissionsOnLaunch: args == ["--request-permissions"]
  )
  if args.contains("--settings") { controller.openSettings() }
  withExtendedLifetime(controller) { app.run() }
} else {
  FileHandle.standardError.write(
    Data("Usage: AutospeakApp [[--simulate-live] [--settings] | --request-permissions | --simulate-render DIRECTORY]\n".utf8))
  exit(2)
}
