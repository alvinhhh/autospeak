import AppKit
import AutospeakCore

let args = Array(CommandLine.arguments.dropFirst())
if args == ["--check-install-location"] {
  // Exercise the same decision as Finder without starting the menu bar app.
  let url = Bundle.main.bundleURL
  if url.pathExtension == "app" {
    guard case .app = InstalledCopy.read(url, identifier: InstallGuide.identifier) else {
      FileHandle.standardError.write(Data("The installation guide could not confirm the app is complete.\n".utf8))
      exit(1)
    }
  }
  print(TemporaryCopy.detect() == nil ? "ready" : "move")
} else if args.first == "--simulate-render", args.count == 2 {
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
  if let copy = TemporaryCopy.detect(arguments: args) {
    // Stay in the Dock while Finder covers the window. There is no menu bar item yet.
    app.setActivationPolicy(.regular)
    let installer = InstallController(copy)
    app.delegate = installer
    withExtendedLifetime(installer) { app.run() }
    exit(0)
  }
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
    Data("Usage: AutospeakApp [[--simulate-live] [--settings] | --request-permissions | --simulate-render DIRECTORY | --check-install-location]\n".utf8))
  exit(2)
}
