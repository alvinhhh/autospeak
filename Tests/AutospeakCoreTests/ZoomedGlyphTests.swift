import XCTest
import CoreGraphics
import CoreText
@testable import AutospeakCore

final class ZoomedGlyphTests: XCTestCase {
    private let engine = PlaceholderMaskEngine()

    func testZoomedDraftsPreserveAccentsCJKAndEmojiInk() throws {
        for app in [SupportedChatApp.discord, .instagram] {
            for zoom: CGFloat in [1.5, 1.75, 2] {
                for scale: CGFloat in [1, 2] {
                    let plan = try draftPlan(app, zoom: zoom, scale: scale)
                    XCTAssertTrue(plan.maskRectLocal.isEmpty)
                    XCTAssertFalse(plan.showsTabHint)
                    for text in ["ÅÉgjpq", "参加", "👩🏽‍💻"] {
                        let label = "\(app), zoom \(zoom), backing \(scale)×, \(text)"
                        let actual = try engine.renderOverlayImageDetailed(plan: plan, ghostText: text)
                        XCTAssertTrue(actual.didDrawText, label)
                        XCTAssertFalse(actual.wasTruncated, label)
                        XCTAssertNil(actual.tabHintFrame, label)
                        try assertUnclipped(actual.image, plan: plan, text: text, label: label)
                    }
                }
            }
        }
    }

    private func draftPlan(_ app: SupportedChatApp, zoom: CGFloat, scale: CGFloat) throws -> GhostOverlayRenderPlan {
        let height: CGFloat = (app == .discord ? 56 : 19) * zoom
        let caretHeight: CGFloat = (app == .discord ? 22 : 17) * zoom
        let box = CGRect(x: 80, y: 450, width: 400, height: height)
        let screen = DisplayDescriptor(
            id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1360, height: 900),
            scaleFactor: scale, isPrimary: true)
        let snapshot = FocusedComposerSnapshot(
            bundleIdentifier: "", appName: "", windowTitle: "", windowFrameAX: screen.appKitFrame,
            inputFrameAX: box,
            caretFrameAX: CGRect(x: box.minX + 72, y: box.midY - caretHeight / 2,
                                 width: 0, height: caretHeight),
            axRole: "AXTextArea", isSecureField: false, isEmpty: false,
            hasKeyboardFocus: true, draft: "draft")
        return try engine.buildRenderPlan(snapshot: snapshot, app: app, displays: [screen], tabHintEnabled: false)
    }

    private func assertUnclipped(_ actual: CGImage, plan: GhostOverlayRenderPlan, text: String,
                                 label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let sx = CGFloat(actual.width) / plan.overlayFrameAppKit.width
        let sy = CGFloat(actual.height) / plan.overlayFrameAppKit.height
        let padding = Int(ceil(plan.fontSize * sy * 2))
        let baseline = try XCTUnwrap(plan.baseline, label, file: file, line: line)
        XCTAssertGreaterThan(baseline, plan.textRectLocal.minY, label, file: file, line: line)
        XCTAssertLessThan(baseline, plan.textRectLocal.maxY, label, file: file, line: line)

        let context = try XCTUnwrap(CGContext(
            data: nil, width: actual.width, height: actual.height + 2 * padding,
            bitsPerComponent: 8, bytesPerRow: actual.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
            file: file, line: line)
        let glyphs = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .init(kCTFontAttributeName as String): ComposerTypography.font(for: plan),
            .init(kCTForegroundColorAttributeName as String): plan.ghostTextColor.cgColor
        ]))
        let ink = CTLineGetBoundsWithOptions(glyphs, .useGlyphPathBounds)
        var x = plan.textRectLocal.minX
        if !ink.isNull, ink.minX < 0 { x += ceil(-ink.minX * sx) / sx }

        // Expand only the canvas and clip. Integer physical padding preserves
        // the glyphs' pixel phase, including when ceil(height * scale) changes sy.
        context.translateBy(x: 0, y: CGFloat(padding))
        context.scaleBy(x: sx, y: sy)
        context.textPosition = CGPoint(x: x, y: (baseline * sy).rounded() / sy)
        if plan.app == .discord { context.setAllowsFontSmoothing(false) }
        CTLineDraw(glyphs, context)
        let reference = try XCTUnwrap(context.makeImage(), file: file, line: line)
        let expectedData = try XCTUnwrap(reference.dataProvider?.data, file: file, line: line)
        let observedData = try XCTUnwrap(actual.dataProvider?.data, file: file, line: line)
        let expected = try XCTUnwrap(CFDataGetBytePtr(expectedData), file: file, line: line)
        let observed = try XCTUnwrap(CFDataGetBytePtr(observedData), file: file, line: line)
        defer { withExtendedLifetime((expectedData, observedData)) {} }
        XCTAssertEqual(reference.bitsPerPixel, 32)
        XCTAssertEqual(actual.bitsPerPixel, 32)

        var total = 0
        var dropped = 0
        var largestDrop = 0
        for y in 0..<reference.height {
            let actualY = y - padding
            let row = expected + y * reference.bytesPerRow
            let actualRow = (0..<actual.height).contains(actualY) ? observed + actualY * actual.bytesPerRow : nil
            var missingRow = 0
            for x in stride(from: 3, to: reference.width * 4, by: 4) where row[x] != 0 {
                let alpha = Int(row[x])
                total += alpha
                // Ignore two alpha levels of rasterization noise, but retain
                // missing ink outside both the text clip and the overlay image.
                missingRow += max(0, alpha - Int(actualRow?[x] ?? 0) - 2)
            }
            dropped += missingRow
            largestDrop = max(largestDrop, missingRow)
        }
        let coverage = Double(total) / 255
        let missing = Double(dropped) / 255
        let worstRow = Double(largestDrop) / 255
        let detail = "\(label): lost \(missing) of \(coverage) alpha pixels; worst row \(worstRow); "
            + "text rect \(plan.textRectLocal), baseline \(baseline), font \(plan.fontSize)"
        XCTAssertGreaterThan(coverage, 1, "Reference must contain visible glyphs: \(label)", file: file, line: line)
        // Compare with the same installed font rather than fixed pixel counts.
        // The row limit also catches a small clipped accent on a longer sample.
        XCTAssertLessThanOrEqual(missing, max(0.5, coverage * 0.001), detail, file: file, line: line)
        XCTAssertLessThanOrEqual(worstRow, 0.5, detail, file: file, line: line)
    }
}
