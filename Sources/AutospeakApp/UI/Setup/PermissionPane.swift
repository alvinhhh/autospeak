import Foundation

/// Use the same System Settings label for the setup instructions and the drag guide.
struct PermissionPane: Sendable {
  let name: String
  let titles: [String]

  private static let settings = Bundle(path: "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex")
  static let screen = screenRecording(in: settings)
  static let accessibility = deviceControl(in: settings)

  static func screenRecording(in bundle: Bundle?) -> Self {
    Self(bundle, keys: ["SCREEN_CAPTURE_HEADER", "SCREENANDAUDIOCAPTURE", "SCREEN_CAPTURE"],
         fallback: "Screen & System Audio Recording", alternate: "Screen Recording")
  }

  static func deviceControl(in bundle: Bundle?) -> Self {
    let current = "Device Control and Data Access"
    let earlier = "Accessibility"
    if #available(macOS 27, *) {
      return Self(bundle, keys: ["ACCESSIBILITY"], fallback: current, alternate: earlier)
    }
    return Self(bundle, keys: ["ACCESSIBILITY"], fallback: earlier, alternate: current)
  }

  private init(_ bundle: Bundle?, keys: [String], fallback: String, alternate: String) {
    // The extension and its resource keys vary between macOS versions.
    let localized = keys.compactMap { key -> String? in
      guard let label = bundle?.localizedString(forKey: key, value: nil, table: nil)
        .trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty, label != key else { return nil }
      return label
    }
    name = localized.first ?? fallback
    titles = localized + [fallback, alternate]
  }
}
