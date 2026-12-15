import XCTest
import CoreText
@testable import AutospeakCore

final class PlaceholderMaskEngineTests: XCTestCase {
    let engine = PlaceholderMaskEngine()
    func plan(_ app: SupportedChatApp, _ patch: CGImage? = nil, width: CGFloat = 480) throws -> GhostOverlayRenderPlan {
        let frame = CGRect(x: 0, y: 0, width: width, height: 40)
        let snapshot = FocusedComposerSnapshot(bundleIdentifier: "", appName: "", windowTitle: "", windowFrameAX: frame,
            inputFrameAX: frame, caretFrameAX: CGRect(x: 8, y: 10, width: 1, height: 18), axRole: "AXTextField", isSecureField: false, isEmpty: true)
        return try engine.buildRenderPlan(snapshot: snapshot, app: app, displays: [
            DisplayDescriptor(id: 1, appKitFrame: frame, scaleFactor: 2, isPrimary: true)
        ], composerPatchImage: patch)
    }

    func scene(_ app: SupportedChatApp, placeholder: Bool, light: Bool = false) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 960, height: 80, bitsPerComponent: 8, bytesPerRow: 3840,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        for y in 0..<80 {
            var rgb = app == .instagram ? [11,13,17] : [34,35,39]
            if app == .messages {
                let r = y < 40 ? 60 - y / 4 : 50 + (y - 40) * 24 / 39
                rgb = [r,r+2,r+6]
            }
            if light { rgb = [241,242,243] }
            ctx.setFillColor(CGColor(srgbRed: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255, alpha: 1))
            ctx.fill(CGRect(x: 0, y: y, width: 960, height: 1))
        }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 16, y: 22, width: 2, height: 36))
        ctx.fillEllipse(in: CGRect(x: 910, y: 24, width: 26, height: 26))
        if placeholder {
            ctx.textPosition = CGPoint(x: 44, y: 30)
            let value = app == .discord ? "Message #general" : app == .messages ? "iMessage" : "Message..."
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [
                .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 26, nil),
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.65, alpha: 1)
            ])), ctx)
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    func testSingleLineWebComposerPreservesTextHeight() throws {
        let box = CGRect(x: 430, y: 974, width: 1162, height: 15)
        let snapshot = composerFixture("com.google.Chrome", inputFrameAX: box)
        let plan = try engine.buildRenderPlan(snapshot: snapshot, app: .instagram, displays: [
            DisplayDescriptor(id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1710, height: 1112), scaleFactor: 2, isPrimary: true)
        ])
        XCTAssertEqual(plan.textRectLocal.height, 15)
    }

    func testCompactFieldsMatchTheNativeTextAndPreserveDraftPixels() throws {
        for (app, height, font, x) in [(SupportedChatApp.messages, 31, 13, 5),
                                      (.discord, 56, 16, 1), (.instagram, 15, 12, 1)] {
            for scale in [1, 2] {
                let box = CGRect(x: 120, y: 730, width: 560, height: height)
                let screen = DisplayDescriptor(id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1360, height: 900),
                                               scaleFactor: CGFloat(scale), isPrimary: true)
                let ctx = try XCTUnwrap(CGContext(data: nil, width: 560 * scale, height: height * scale, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.setFillColor(CGColor(gray: 0.13, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
                ctx.textPosition = CGPoint(x: x * scale, y: Int((Double(height) * 0.5 - Double(font) * 0.35) * Double(scale)))
                let label = app == .messages ? "iMessage" : "Message…"
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: [
                    .init(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.system, CGFloat(font * scale), nil)!,
                    .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.55, alpha: 1)
                ])), ctx)
                let patch = try XCTUnwrap(ctx.makeImage())
                func renderPlan(draft: String?) throws -> GhostOverlayRenderPlan {
                    let caret = draft == nil ? nil : CGRect(x: 196.5, y: box.midY - 7, width: 0, height: 14)
                    let snapshot = FocusedComposerSnapshot(bundleIdentifier: "", appName: "", windowTitle: "",
                        windowFrameAX: screen.appKitFrame, inputFrameAX: box, caretFrameAX: caret,
                        axRole: app == .messages ? "AXTextField" : "AXTextArea", isSecureField: false,
                        isEmpty: draft == nil, draft: draft)
                    return try engine.buildRenderPlan(snapshot: snapshot, app: app, displays: [screen], composerPatchImage: patch)
                }
                let empty = try renderPlan(draft: nil)
                XCTAssertLessThanOrEqual(empty.maskRectLocal.minX, CGFloat(x))
                XCTAssertLessThan(abs(CGFloat(font) - empty.fontSize), 2.1)
                XCTAssertNotNil(empty.baseline)
                XCTAssertLessThan(empty.maskRectLocal.maxX, 125)
                let typing = try renderPlan(draft: "maybe")
                XCTAssertTrue(typing.maskRectLocal.isEmpty)
                XCTAssertGreaterThan(typing.textRectLocal.minX, 76.5)
                let result = try engine.renderOverlayImageDetailed(plan: typing, ghostText: " tomorrow?", composerPatchImage: patch)
                XCTAssertTrue(result.didDrawText)
                XCTAssertFalse(result.wasTruncated)
                let data = try XCTUnwrap(result.image.dataProvider?.data) as Data
                for y in 0..<result.image.height {
                    let start = y * result.image.bytesPerRow
                    XCTAssertTrue(data[start..<(start + 77 * scale * 4)].allSatisfy { $0 == 0 })
                }
            }
        }
    }

    func testErasureAndGhost() throws {
        for app in [SupportedChatApp.discord, .instagram, .messages] {
            let dirty = try scene(app, placeholder: true), clean = try scene(app, placeholder: false)
            let p = try plan(app, dirty)
            XCTAssertEqual(p.strategy, app == .messages ? .verticalGradientClone : .flatSolidColor)
            if app != .messages {
                XCTAssertEqual(p.sampledBackgroundColor, app == .discord ? RGBA8Color(r:34,g:35,b:39) : RGBA8Color(r:11,g:13,b:17))
            }
            func composite(_ text: String) throws -> Data {
                let overlay = try engine.renderOverlayImage(plan: p, ghostText: text, composerPatchImage: dirty)
                let image = try engine.compositeOverlay(overlay, onto: dirty, at: .zero)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            let erased = try composite("")
            let reference = try XCTUnwrap(clean.dataProvider?.data) as Data
            var sum = 0.0
            for i in erased.indices {
                let delta = Double(erased[i]) - Double(reference[i])
                sum += delta * delta
            }
            XCTAssertLessThan(sqrt(sum / Double(erased.count)), 0.4)
            let ghost = try composite(String(repeating: "Hello\nthere ", count: 30))
            XCTAssertNotEqual(ghost, erased)
            for y in 0..<80 {
                let row = y * 3840
                let right = row + Int(p.textRectLocal.maxX * 2) * 4
                XCTAssertEqual(ghost[right..<row+3840], reference[right..<row+3840])
                XCTAssertEqual(ghost[row..<row+80], reference[row..<row+80])
            }
        }
    }

    func testGeometryAndContrast() throws {
        let narrow = try plan(.discord, width: 70)
        XCTAssertEqual(narrow.maskRectLocal.minX, 11)
        XCTAssertLessThanOrEqual(narrow.textRectLocal.maxX, 70)
        XCTAssertThrowsError(try plan(.messages, width: 39))
        XCTAssertLessThan(try plan(.instagram, scene(.instagram, placeholder: false, light: true)).ghostTextColor.r,
                          try plan(.instagram).ghostTextColor.r)
        let shortRender = try engine.renderOverlayImageDetailed(plan: try plan(.discord), ghostText: "hey")
        XCTAssertFalse(shortRender.wasTruncated)
        XCTAssertTrue(shortRender.didDrawText)
        // Too narrow even for an ellipsis (6.5pt) -> Core Text returns nil line so didDrawText MUST be false!
        let tinyRender = try engine.renderOverlayImageDetailed(plan: narrow, ghostText: "This is a much longer reply with a hidden suffix that does not fit")
        XCTAssertTrue(tinyRender.wasTruncated)
        XCTAssertFalse(tinyRender.didDrawText)
        // Normal width with long text -> truncates with ellipsis AND draws text!
        let longRender = try engine.renderOverlayImageDetailed(plan: try plan(.discord, width: 220), ghostText: "This is a much longer reply with a hidden suffix that does not fit")
        XCTAssertTrue(longRender.wasTruncated)
        XCTAssertTrue(longRender.didDrawText)

        // Subpixel exact-width Core Text truncation check: width slightly smaller than measured line MUST set wasTruncated == true!
        let sampleText = "Rooms to open today?"
        let attrs: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.system, 15, nil)!
        ]
        let measuredWidth = CTLineGetTypographicBounds(
            CTLineCreateWithAttributedString(NSAttributedString(string: sampleText, attributes: attrs)),
            nil, nil, nil
        )
        let tightPlan = GhostOverlayRenderPlan(
            overlayFrameAppKit: CGRect(x: 0, y: 0, width: CGFloat(measuredWidth) + 20, height: 40),
            textRectLocal: CGRect(x: 10, y: 5, width: CGFloat(measuredWidth) - 0.25, height: 30),
            maskRectLocal: CGRect(x: 10, y: 5, width: CGFloat(measuredWidth) - 0.25, height: 30),
            scaleFactor: 2,
            strategy: .flatSolidColor,
            sampledBackgroundColor: RGBA8Color(r: 34, g: 35, b: 39),
            ghostTextColor: RGBA8Color(r: 200, g: 200, b: 200, a: 120),
            fontSize: 15,
            featherWidth: 2
        )
        XCTAssertTrue(try engine.renderOverlayImageDetailed(plan: tightPlan, ghostText: sampleText).wasTruncated)

        // Malicious / arbitrary public GhostOverlayRenderPlan bounds must throw invalidGeometry, never trap!
        let nanPlan = GhostOverlayRenderPlan(
            overlayFrameAppKit: CGRect(x: 0, y: 0, width: 200, height: 40),
            textRectLocal: CGRect(x: CGFloat.nan, y: 5, width: 100, height: 30),
            maskRectLocal: CGRect(x: 300, y: 5, width: 100, height: 30),
            scaleFactor: 2,
            strategy: .verticalGradientClone,
            sampledBackgroundColor: RGBA8Color(r: 34, g: 35, b: 39),
            ghostTextColor: RGBA8Color(r: 200, g: 200, b: 200, a: 120),
            fontSize: 15,
            featherWidth: 2
        )
        XCTAssertThrowsError(try engine.renderOverlayImageDetailed(plan: nanPlan, ghostText: "hi"))
    }
}
