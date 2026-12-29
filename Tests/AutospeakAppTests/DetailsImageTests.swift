import AutospeakCore
import CoreGraphics
import ImageIO
import XCTest
@testable import AutospeakApp

final class DetailsImageTests: XCTestCase {
  func testEachTranscriptReadChecksAccessBeforeInspectingTheAnchor() throws {
    let snapshot = FocusedComposerSnapshot(
      bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Chat",
      windowFrameAX: window, inputFrameAX: second, axRole: "AXTextField",
      isSecureField: false, isEmpty: true, processID: 47)
    let anchor = ConversationAnchor(path: [], app: .messages, settings: .init())
    let reader = ConversationReader(anchor: anchor, snapshot: snapshot)
    // The empty path cannot touch an app. Denial must take precedence over
    // the normal unavailable-list result, even on the second traversal.
    XCTAssertNil(try reader.read(hasScreenAccess: { true }).page)
    XCTAssertThrowsError(try reader.read(hasScreenAccess: { false })) { error in
      guard case AutospeakError.privacyBlocked = error else { return XCTFail("Expected access denial") }
    }
  }

  @MainActor func testAccessLossBeforeDuringAndAfterCaptureRejectsTheWholeRead() async {
    await Self.assertScreenAccessChecks()
  }

  private static func assertScreenAccessChecks() async {
    for initiallyAllowed in [false, true] {
      for allowedAtEnd in [false, true] {
        for interrupted in [false, true] {
          var allowed = initiallyAllowed
          var calls = 0
          do {
            let result = try await ScreenCaptureService.withScreenAccess(check: { allowed }) {
              calls += 1
              allowed = allowedAtEnd
              if interrupted { throw AutospeakError.captureUnavailable("Interrupted") }
              return 42
            }
            XCTAssertTrue(initiallyAllowed && allowedAtEnd && !interrupted)
            XCTAssertEqual(result, 42)
          } catch AutospeakError.privacyBlocked {
            XCTAssertFalse(initiallyAllowed && allowedAtEnd)
          } catch AutospeakError.captureUnavailable {
            XCTAssertTrue(initiallyAllowed && allowedAtEnd && interrupted)
          } catch {
            XCTFail("Unexpected capture error")
          }
          XCTAssertEqual(calls, initiallyAllowed ? 1 : 0)
        }
      }
    }
  }

  private typealias Source = ScreenCaptureService.DetailsSource
  private typealias Line = ScreenCaptureService.RecognizedLine
  private let window = CGRect(x: 0, y: 0, width: 64, height: 64)
  private let first = CGRect(x: 4, y: 4, width: 48, height: 22)
  private let second = CGRect(x: 4, y: 34, width: 48, height: 22)

  private func source(_ messages: [ChatMessage], frames: [CGRect], limited: Bool = false) -> Source? {
    var regions = MessageRegions()
    for frame in frames { regions.record(row: frame, body: frame, author: .other) }
    return Source(page: ConversationPage(messages: messages, reachedReadLimit: limited), regions: regions)
  }

  private func bitmap(_ size: Int) throws -> CGContext {
    try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  }

  private func whiteImage(_ size: Int = 64) throws -> CGImage {
    let canvas = try bitmap(size)
    canvas.setFillColor(gray: 1, alpha: 1)
    canvas.fill(CGRect(x: 0, y: 0, width: size, height: size))
    return try XCTUnwrap(canvas.makeImage())
  }

  private func assertMask(_ image: CGImage, x: Range<Int>, y: Range<Int>) throws {
    XCTAssertEqual(image.width, 64)
    XCTAssertEqual(image.height, 64)
    let canvas = try bitmap(64)
    canvas.draw(image, in: window)
    let bytes = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
    for row in 0..<64 {
      for column in 0..<64 {
        let offset = row * canvas.bytesPerRow + column * 4
        let white = x.contains(column) && y.contains(row)
        let expected: UInt8 = white ? 255 : 0
        if bytes[offset] != expected || bytes[offset + 1] != expected ||
            bytes[offset + 2] != expected || bytes[offset + 3] != 255 {
          XCTFail("Unexpected pixel at (\(column), \(row))")
          return
        }
      }
    }
  }

  private func line(_ text: String, y: CGFloat = 8) -> Line {
    Line(text: text, box: CGRect(x: 8 / 64.0, y: (64 - y - 6) / 64, width: 24 / 64.0, height: 6 / 64.0))
  }

  func testSensitiveAXTextBlocksImageEvenWhenOCRWouldOnlyReadSafeWords() {
    XCTAssertNil(source([.init("hello\npassword: apricot", author: .other)], frames: [first]))
    XCTAssertNil(source([.init("verification code", author: .me, visible: false),
                         .init("123456", author: .other)], frames: [first]))
    XCTAssertNil(source([.init("verification code", author: .other), .init("elsewhere", author: .me),
                         .init("9876", author: .other)], frames: [first, second]))
    // The history sanitizer collapses this line break into a space.
    XCTAssertNil(source([.init("4111 1111\n1111 1111", author: .other)], frames: [first]))
  }

  func testAttachmentBetweenCodeAndLabelCannotAuthorizeAnImage() {
    let attachment = ChatMessage("", author: .me, media: .image)
    let label = ChatMessage("verification code:", author: .me, visible: false)
    let digits = ChatMessage("123456", author: .other)
    XCTAssertNil(source([label, attachment, digits], frames: [first]))
    XCTAssertNil(source([digits, attachment, .init("is your login code", author: .me)], frames: [first]))
    XCTAssertNotNil(source([attachment, .init("lunch at noon?", author: .other)], frames: [first]))
  }

  func testUnverifiedBodiesCannotAuthorizeAnImage() {
    let message = ChatMessage("hello", author: .other)
    XCTAssertNil(source([message], frames: [first], limited: true))
    XCTAssertNil(source([message, message], frames: [first]))
    XCTAssertNil(source([.init("hello", author: .other, visible: false)], frames: [first]))
    XCTAssertNil(source([.init("hello", author: .unknown)], frames: [first]))
    XCTAssertNil(source([.init("", author: .other, media: .image)], frames: [first]))
  }

  func testPartialOrReplacedTextAndMisplacedRecognitionsFallBackToAX() throws {
    let details = try XCTUnwrap(source([.init("coffee tomorrow", author: .other),
                                        .init("yes", author: .participant("Sam"))], frames: [first, second]))
    let image = try whiteImage()
    let coffee = line("coffee"), tomorrow = line("tomorrow", y: 16), yes = line("yes", y: 40)
    func png(_ lines: [Line]) -> Data? {
      details.png(from: image, window: window, expectedWindow: window, pane: window) { _ in lines }
    }
    XCTAssertNotNil(png([coffee, tomorrow, yes]))
    XCTAssertNil(png([]))
    XCTAssertNil(png([coffee, tomorrow]))
    XCTAssertNil(png([coffee, yes]))
    XCTAssertNil(png([coffee, line("later", y: 16), yes]))
    XCTAssertNil(png([line("yes"), line("coffee tomorrow", y: 40)]))
    XCTAssertNil(png([coffee, tomorrow, yes, line(" ", y: 48)]))
    XCTAssertNil(png([coffee, tomorrow, yes, line("password: apricot", y: 48)]))
    XCTAssertNil(details.png(from: image, window: window, expectedWindow: window, pane: window) { _ in
      throw CocoaError(.fileReadUnknown)
    })
  }

  func testChangedWindowOrAmbiguousGeometryStopsBeforeOCR() throws {
    let image = try whiteImage()
    let message = ChatMessage("hello", author: .other)
    let details = try XCTUnwrap(source([message], frames: [first]))
    func unexpected(_ image: CGImage) -> [Line] {
      XCTFail("Unverified image reached OCR")
      return []
    }
    XCTAssertNil(details.png(from: image, window: window.offsetBy(dx: 0.25, dy: 0), expectedWindow: window,
                             pane: window, recognize: unexpected))
    XCTAssertNil(details.png(from: image, window: window, expectedWindow: window,
                             pane: window.offsetBy(dx: 0, dy: 60), recognize: unexpected))
    XCTAssertNil(source([message, message], frames: [first, first.offsetBy(dx: 0, dy: 10)]))
    XCTAssertNil(source([message, .init("", author: .other, media: .image)], frames: [first, first]))
    for rect in [CGRect.null, .infinite, .zero, CGRect(x: 5, y: 5, width: -3, height: 2)] {
      XCTAssertNil(ScreenCaptureService.incomingImage(image, topLeftRects: [first, rect]))
    }
  }

  func testMediaLabelDoesNotExposeAnAttachmentBesideVerifiedText() throws {
    let details = try XCTUnwrap(source([.init("hello", author: .other), .init("", author: .other, media: .image)],
                                       frames: [first, second]))
    let image = try whiteImage()
    XCTAssertNotNil(details.png(from: image, window: window, expectedWindow: window, pane: window) { masked in
      try self.assertMask(masked, x: 4..<52, y: 4..<26)
      return [self.line("hello")]
    })
  }

  func testAttachmentRequiresMatchingPostAndItsOwnReadableContent() throws {
    let image = try whiteImage()
    let media = ChatMessage("", author: .participant("Sam"), id: "a", media: .image)
    let page = ConversationPage(messages: [media])
    func source(id: String, author: ChatMessage.Author = .other) -> Source? {
      var regions = MessageRegions()
      regions.record(row: first, body: first, author: author, attachmentID: id)
      return Source(page: page, regions: regions)
    }
    XCTAssertNil(source(id: "b"))
    XCTAssertNil(source(id: "a", author: .me))
    let details = try XCTUnwrap(source(id: "a"))
    func png(_ lines: [Line]) -> Data? {
      details.png(from: image, window: window, expectedWindow: window, pane: window) { _ in lines }
    }
    XCTAssertNil(png([]))
    XCTAssertNil(png([line("login code:"), line("123456", y: 16)]))
    XCTAssertNil(png([line("outside", y: 40)]))
    let bytes = try XCTUnwrap(png([line("trail map")]))
    let data = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
    let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(data, 0, nil))
    try assertMask(decoded, x: 4..<52, y: 4..<26)
  }

  func testInvalidOrCrossingVisionBoxCannotAuthorizeMorePixels() throws {
    let details = try XCTUnwrap(source([.init("hello", author: .other)], frames: [first]))
    let image = try whiteImage()
    for box in [CGRect.null, .infinite, .zero, CGRect(x: 0, y: 0, width: 1, height: 1),
                CGRect(x: 0.25, y: 0.75, width: -0.125, height: 0.125),
                CGRect(x: CGFloat.nan, y: 0.75, width: 0.125, height: 0.125)] {
      XCTAssertNil(details.png(from: image, window: window, expectedWindow: window, pane: window) { _ in
        [Line(text: "hello", box: box)]
      })
    }
  }

  func testFractionalWindowAndPaneMaskBeforeOCRAndAgainBeforeEncoding() throws {
    let frame = CGRect(x: -430.25, y: -18.5, width: 64, height: 64)
    func global(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: frame.minX, dy: frame.minY) }
    // At 1.5x the pane occupies [8,72) x [12,76) in the full image.
    let pane = global(CGRect(x: 5.25, y: 7.75, width: 43, height: 43))
    let body = global(CGRect(x: 8.25, y: 12.5, width: 22.5, height: 12.25))
    let details = try XCTUnwrap(source([.init("earlier", author: .me), .init("hello", author: .other)],
                                       frames: [body]))
    let image = try whiteImage(96)
    let png = try XCTUnwrap(details.png(from: image, window: frame, expectedWindow: frame, pane: pane) { masked in
      try self.assertMask(masked, x: 5..<38, y: 7..<25)
      let box = CGRect(x: 8.25 / 64, y: 45.75 / 64, width: 24.5 / 64, height: 8.5 / 64)
      return [Line(text: "hello", box: box)]
    })
    let data = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
    let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(data, 0, nil))
    try assertMask(decoded, x: 9..<32, y: 10..<18)
  }
}
