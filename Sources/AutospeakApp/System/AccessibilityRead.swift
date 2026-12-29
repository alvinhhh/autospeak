import ApplicationServices
import AutospeakCore
import Foundation
import os

// An unsupported attribute is ordinary. Losing contact with the app is
// different: an unread row could be the newest message or the sender header.
enum AccessibilityRead {
  // A transcript can be read off the main thread while the editor is being
  // rechecked. A failure belongs only to the synchronous read that saw it.
  @TaskLocal private static var failure: OSAllocatedUnfairLock<Bool>?

  static var interrupted: Bool { failure?.withLock { $0 } == true }

  static func complete<Value>(_ operation: () -> Value) throws -> Value {
    let flag = OSAllocatedUnfairLock(initialState: false)
    let result = $failure.withValue(flag, operation: operation)
    guard !flag.withLock({ $0 }) else {
      throw AutospeakError.captureUnavailable("Couldn’t finish reading the chat.")
    }
    return result
  }

  private static func invalidatesRead(_ error: AXError) -> Bool {
    switch error {
    case .cannotComplete, .invalidUIElement, .apiDisabled, .failure:
      failure?.withLock { $0 = true }
      return true
    default:
      return false
    }
  }

  // Once the result is unusable, don't enter another blocking AX fallback.
  static func request(_ operation: () -> AXError) -> Bool {
    guard !interrupted else { return false }
    let status = operation()
    if status == .success { return true }
    _ = invalidatesRead(status)
    return false
  }

  // Only the foreground application's own focus probe gets a shorter wait.
  // Restore the handle before it can be retained or used to enable accessibility.
  static func focusProbe<Value>(limited: Bool, setTimeout: (Float) -> AXError,
                                read: () -> Value?) -> Value? {
    guard !interrupted else { return nil }
    guard limited, setTimeout(0.2) == .success else { return read() }
    defer { _ = setTimeout(0) }
    return read()
  }

  static func attributes(_ element: AXUIElement, _ names: [String]) -> [Any]? {
    batch(count: names.count) {
      AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], $0)
    }
  }

  static func batch(count: Int, _ read: (UnsafeMutablePointer<CFArray?>) -> AXError) -> [Any]? {
    var result: CFArray?
    guard request({ read(&result) }) else { return nil }
    guard let values = result as? [Any], values.count == count else {
      failure?.withLock { $0 = true }
      return nil
    }
    // A batch can succeed while one slot holds an AX error.
    for value in values {
      let object = value as CFTypeRef
      guard CFGetTypeID(object) == AXValueGetTypeID() else { continue }
      let value = object as! AXValue
      var error = AXError.success
      if AXValueGetType(value) == .axError, AXValueGetValue(value, .axError, &error),
         invalidatesRead(error) { return nil }
    }
    return values
  }
}
