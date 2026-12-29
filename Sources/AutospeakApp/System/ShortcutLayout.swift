import Carbon

/// Only shortcut bindings survive translation. No event text is read or stored.
struct ShortcutLayout: Sendable {
  enum Binding: UInt8, Sendable {
    case one = 1, two, three, four, five, d, r, other

    var number: Int? {
      switch self {
      case .one, .two, .three, .four, .five: Int(rawValue)
      case .d, .r, .other: nil
      }
    }
  }

  private let keys: [Binding]
  private let shiftedDigits: [Int64: Int]

  subscript(code: Int64) -> Binding {
    guard code >= 0, code < keys.count else { return .other }
    return keys[Int(code)]
  }

  func shiftedDigit(_ code: Int64) -> Int? { shiftedDigits[code] }

  init(optionProducesText: (UInt16) -> Bool = { _ in true },
       shifted: (UInt16) -> Unicode.Scalar? = { _ in nil },
       unmodified: (UInt16) -> Unicode.Scalar?) {
    // Printable ANSI/ISO and JIS positions only. Keep keypad keys native.
    var bindings = [Binding](repeating: .other, count: kVK_JIS_Underscore + 1)
    var digits: [Int64: Int] = [:]
    for code in bindings.indices {
      switch code {
      case 0...35, 37...47, kVK_ANSI_Grave, kVK_JIS_Yen, kVK_JIS_Underscore: break
      default: continue
      }
      let key = UInt16(code)
      guard let scalar = unmodified(key) else { continue }
      switch scalar {
      // Even a matching letter may start composition with Option held.
      case "d", "D": if optionProducesText(key) { bindings[code] = .d }
      case "r", "R": if optionProducesText(key) { bindings[code] = .r }
      case "1": bindings[code] = .one
      case "2": bindings[code] = .two
      case "3": bindings[code] = .three
      case "4": bindings[code] = .four
      case "5": bindings[code] = .five
      default:
        // On AZERTY the unmodified row types symbols. Leave those alone
        // and match the actual digit when the writer holds Shift.
        if let shifted = shifted(key), ("1"..."5").contains(shifted) {
          digits[Int64(key)] = Int(shifted.value - 48)
        }
      }
    }
    keys = bindings
    shiftedDigits = digits
  }

  static let unavailable = ShortcutLayout { _ in nil }
  static let us = ShortcutLayout { code in
    switch Int(code) {
    case kVK_ANSI_D: return "d"
    case kVK_ANSI_R: return "r"
    case kVK_ANSI_1: return "1"
    case kVK_ANSI_2: return "2"
    case kVK_ANSI_3: return "3"
    case kVK_ANSI_4: return "4"
    case kVK_ANSI_5: return "5"
    default: return nil
    }
  }

  @MainActor static func current() -> ShortcutLayout {
    // A composing input method may have a different underlying ASCII layout.
    // Only trust the selected source's own mapping.
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
    else { return .unavailable }
    return withExtendedLifetime(source) {
      let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
      guard CFDataGetLength(data) >= MemoryLayout<UCKeyboardLayout>.size,
            let bytes = CFDataGetBytePtr(data) else { return .unavailable }
      let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
      let keyboardType = UInt32(LMGetKbdType())
      func translate(_ code: UInt16, modifiers: UInt32) -> Unicode.Scalar? {
        var deadState: UInt32 = 0
        var length = 0
        var unit: UniChar = 0
        let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers,
                                    keyboardType, 0, &deadState, 1, &length, &unit)
        guard status == noErr, deadState == 0, length == 1 else { return nil }
        return Unicode.Scalar(unit)
      }
      return ShortcutLayout(optionProducesText: { translate($0, modifiers: UInt32(optionKey >> 8)) != nil },
                            shifted: { translate($0, modifiers: UInt32(shiftKey >> 8)) },
                            unmodified: { translate($0, modifiers: 0) })
    }
  }
}
