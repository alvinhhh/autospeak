import CoreGraphics
import CoreText
import Foundation

enum ComposerTypography {
    private struct Face {
        let name: String
        let sizeRatio: CGFloat
        let widthRatio: CGFloat
    }

    // Discord's web font is usually private to its renderer. Only use a locally
    // registered face. Core Text can silently substitute a different family.
    private static let discord: Face? = {
        let native = CTFontCreateWithName("gg sans" as CFString, 16, nil)
        if (CTFontCopyFamilyName(native) as String).lowercased() == "gg sans" {
            return Face(name: CTFontCopyPostScriptName(native) as String, sizeRatio: 1, widthRatio: 1)
        }
        // Match the cap height, x-height and advance of the 16 pt placeholder.
        let fallback = Face(name: "AdelleSansDevanagari-Regular", sizeRatio: 15.25 / 16, widthRatio: 0.955)
        let font = CTFontCreateWithName(fallback.name as CFString, 16, nil)
        return CTFontCopyPostScriptName(font) as String == fallback.name ? fallback : nil
    }()

    static func font(for plan: GhostOverlayRenderPlan) -> CTFont {
        if plan.app == .discord, let face = discord {
            var matrix = CGAffineTransform(scaleX: face.widthRatio, y: 1)
            return CTFontCreateWithName(face.name as CFString, plan.fontSize * face.sizeRatio, &matrix)
        }
        return CTFontCreateUIFontForLanguage(.system, plan.fontSize, nil)!
    }
}

/// A keyboard hint drawn independently of the suggested text. It never changes
/// the measured line width, the insertion token or mouse handling in the editor.
enum TabHint {
    struct Layout {
        let frame: CGRect
        let hasLabel: Bool
    }

    static func layout(after end: CGFloat, in rect: CGRect, scale: CGFloat) -> Layout? {
        guard rect.height >= 14, end.isFinite, scale.isFinite, scale > 0 else { return nil }
        let height = floor(min(20, rect.height) * scale) / scale
        guard height >= 14 else { return nil }
        let y = min(rect.maxY - height, max(rect.minY, ((rect.midY - height / 2) * scale).rounded() / scale))
        for label in [true, false] {
            let gap: CGFloat = label ? 8 : 5
            let x = ceil((end + gap) * scale) / scale
            let width: CGFloat = label ? (height >= 18 ? 46 : 40) : 20
            if x + width <= rect.maxX {
                return Layout(frame: CGRect(x: x, y: y, width: width, height: height), hasLabel: label)
            }
        }
        return nil
    }

    static func draw(_ layout: Layout, in context: CGContext, background: RGBA8Color, scale: CGFloat) {
        let frame = layout.frame
        let dark = background.relativeLuminance < 0.5
        let foreground: CGFloat = dark ? 1 : 0
        let ink = CGColor(gray: foreground, alpha: dark ? 0.49 : 0.55)
        let compact = frame.height < 18
        let radius: CGFloat = compact ? 3 : 4
        let bottom: CGFloat = compact ? 1 : 2
        let inside = CGRect(x: frame.minX + 1, y: frame.minY + bottom, width: frame.width - 2,
                            height: frame.height - bottom - 1)
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.addPath(CGPath(roundedRect: inside, cornerWidth: radius - 1, cornerHeight: radius - 1, transform: nil))
        context.setFillColor(CGColor(gray: foreground, alpha: 0.16))
        context.fillPath(using: .evenOdd)

        // Draw ⇥ as strokes so it has the same alignment in every system language.
        let unit: CGFloat = compact ? 0.84 : 1
        let centerY = inside.midY
        let origin = layout.hasLabel ? frame.minX + (compact ? 5 : 6.5) : frame.midX - 5.5 * unit
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin + x * unit, y: centerY + y * unit)
        }
        context.setStrokeColor(ink)
        context.setLineWidth(1.25 * unit)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.move(to: point(0, 0))
        context.addLine(to: point(8, 0))
        context.move(to: point(4.5, 3.5))
        context.addLine(to: point(8, 0))
        context.addLine(to: point(4.5, -3.5))
        context.move(to: point(11, -4.25))
        context.addLine(to: point(11, 4.25))
        context.strokePath()

        guard layout.hasLabel else { return }
        let font = CTFontCreateUIFontForLanguage(.system, compact ? 10.5 : 12, nil)!
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Tab", attributes: [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): ink
        ]))
        let baseline = ((centerY - CTFontGetCapHeight(font) / 2) * scale).rounded() / scale
        context.textPosition = CGPoint(x: point(15, 0).x, y: baseline)
        CTLineDraw(line, context)
    }
}
