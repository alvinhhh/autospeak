import AutospeakCore
import SwiftUI

struct SettingsView: View {
  @ObservedObject var c: AutospeakCoordinator
  let tracker: AccessibilityTracker
  let capture: ScreenCaptureService
  @ObservedObject private var diagnostics = RuntimeDiagnostics.shared
  @State private var login = "Unchecked"
  @State private var loginCheckGeneration = 0

  private func runLoginCheck() {
    loginCheckGeneration += 1
    let expectedGeneration = loginCheckGeneration
    let snapshotConfig = c.config
    login = "Checking…"
    Task {
      let ok = await CodexBackend(config: snapshotConfig).checkLoginStatus()
      if loginCheckGeneration == expectedGeneration {
        login = ok ? "Signed in" : "Unavailable"
      }
    }
  }

  var body: some View {
    Form {
      Section("Enabled Apps") {
        ForEach([SupportedChatApp.messages, .discord, .instagram, .genericBrowserChat], id: \.self)
        { app in
          Toggle(
            app.displayName,
            isOn: Binding(
              get: { c.config.enabledApps.contains(app) },
              set: {
                if $0 { c.config.enabledApps.insert(app) } else { c.config.enabledApps.remove(app) }
              }))
        }
        TextField(
          "Allowed HTTPS browser chat hosts (comma separated)",
          text: Binding(
            get: { c.config.allowedBrowserChatHosts.sorted().joined(separator: ", ") },
            set: {
              let hosts = $0.components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
              c.config.allowedBrowserChatHosts = Set(hosts)
            }))
      }
      Section("Style & Privacy") {
        Picker("Persona Style", selection: $c.config.personaStyle) {
          ForEach(ReplyPersonaStyle.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }
        if c.config.personaStyle == .custom {
          TextField("Custom style (stored locally; avoid personal secrets)", text: $c.config.customStylePrompt)
          HStack {
            Text("Stored in local preferences and sent with requests (recognized secrets redacted).")
              .font(.caption)
              .foregroundStyle(.secondary)
            Spacer()
            Button("Clear") { c.config.customStylePrompt = "" }
          }
        }
        Toggle("Attach cropped, redacted conversation screenshot for More Details", isOn: $c.config.attachScreenshotForDetails)
        Text("Default is text-only. Private-browsing blocking depends on metadata exposed by your browser.")
          .font(.caption)
          .foregroundStyle(.secondary)
        TextField(
          "Excluded title keywords (comma separated)",
          text: Binding(
            get: { c.config.excludedTitleKeywords.joined(separator: ",") },
            set: {
              c.config.excludedTitleKeywords = $0.components(separatedBy: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
              }.filter { !$0.isEmpty }
            }))
      }
      Section("Codex CLI Backend") {
        TextField(
          "Codex binary path (blank = auto-detect trusted install)",
          text: Binding(
            get: { c.config.codexExecutablePath ?? "" },
            set: { c.config.codexExecutablePath = $0.isEmpty ? nil : $0 }))
        TextField(
          "Model override",
          text: Binding(
            get: { c.config.codexModel ?? "" }, set: { c.config.codexModel = $0.isEmpty ? nil : $0 }))
        HStack {
          Text("Codex CLI · " + login)
          Button("Check Login") {
            runLoginCheck()
          }
        }
      }
      if let reason = diagnostics.lastIssue {
        Section("Last diagnostic") { Text(reason) }
      }
      Section("macOS Permissions") {
        HStack {
          Button(AXIsProcessTrusted() ? "Device Control (Accessibility) granted" : "Request Device Control (Accessibility)") {
            tracker.requestAccessibilityPermissionIfNeeded()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
              NSWorkspace.shared.open(url)
            }
          }
          Button(
            capture.hasScreenRecordingPermission()
              ? "Screen Recording granted" : "Request Screen Recording"
          ) {
            capture.requestScreenRecordingPermission()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
              NSWorkspace.shared.open(url)
            }
          }
        }
      }
    }
    .formStyle(.grouped)
    .frame(width: 540, height: 610)
    .task {
      if login == "Unchecked" {
        runLoginCheck()
      }
    }
    .onChange(of: c.config.codexExecutablePath) { _, _ in
      loginCheckGeneration += 1
      login = "Unchecked"
    }
    .onChange(of: c.config.codexModel) { _, _ in
      loginCheckGeneration += 1
      login = "Unchecked"
    }
  }
}
