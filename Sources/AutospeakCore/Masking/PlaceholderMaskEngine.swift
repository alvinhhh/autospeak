import CoreGraphics
import CoreText
import Foundation

public struct RenderedGhostOverlay: Sendable {
    public let image: CGImage
    public let wasTruncated: Bool
    public let didDrawText: Bool
    public let tabHintFrame: CGRect?

    public init(image: CGImage, wasTruncated: Bool, didDrawText: Bool, tabHintFrame: CGRect? = nil) {
        self.image = image
        self.wasTruncated = wasTruncated
        self.didDrawText = didDrawText
        self.tabHintFrame = tabHintFrame
    }
}

public struct PlaceholderMaskEngine: Sendable {
    public init() {}

    private func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
        guard width > 0, height > 0, width <= 64_000_000 / height,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { throw AutospeakError.invalidGeometry("Invalid bitmap dimensions") }
        return context
    }

    // Bitmap memory and capture rows both start at the top of the image.
    private func pixels(_ image: CGImage) throws -> CGContext {
        let context = try bitmap(image.width, image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context
    }

    private func median(_ colors: [RGBA8Color]) -> RGBA8Color {
        func channel(_ key: KeyPath<RGBA8Color, UInt8>) -> UInt8 {
            colors.map { $0[keyPath: key] }.sorted()[colors.count / 2]
        }
        return RGBA8Color(r: channel(\.r), g: channel(\.g), b: channel(\.b), a: channel(\.a))
    }

    private func rowColor(_ context: CGContext, y: Int, xs: Range<Int>) -> RGBA8Color {
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self) + y * context.bytesPerRow
        let samples = stride(from: xs.lowerBound, to: xs.upperBound, by: max(1, xs.count / 48))
        func read(_ x: Int) -> RGBA8Color {
            let p = bytes + x * 4
            func straight(_ c: UInt8) -> UInt8 { UInt8(clamping: Int(c) * 255 / max(1, Int(p[3]))) }
            return RGBA8Color(r: straight(p[0]), g: straight(p[1]), b: straight(p[2]), a: p[3])
        }
        // Most rows have a single color, including vertical gradients.
        let first = UnsafeRawPointer(bytes + xs.lowerBound * 4).loadUnaligned(as: UInt32.self)
        for x in samples where UnsafeRawPointer(bytes + x * 4).loadUnaligned(as: UInt32.self) != first {
            return median(samples.map(read))
        }
        return read(xs.lowerBound)
    }

    /// Sample rectangle uses top-left image pixels.
    public func sampleInteriorBackground(_ image: CGImage, in region: CGRect) throws -> (color: RGBA8Color, strategy: MaskingStrategy) {
        try sampleInteriorBackground(pixels(image), in: region)
    }

    private func sampleInteriorBackground(_ context: CGContext, in region: CGRect) throws -> (color: RGBA8Color, strategy: MaskingStrategy) {
        let clip = region.intersection(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        guard CoordinateConverter.usable(clip) else { throw AutospeakError.invalidGeometry("Empty sample region") }
        let minX = max(0, Int(floor(clip.minX)))
        let maxX = min(context.width, Int(ceil(clip.maxX)))
        let minY = max(0, Int(floor(clip.minY)))
        let maxY = min(context.height, Int(ceil(clip.maxY)))
        guard minX < maxX, minY < maxY else { throw AutospeakError.invalidGeometry("Empty sample pixel range") }
        let xs = minX..<maxX
        let rows = stride(from: minY, to: maxY, by: max(1, (maxY - minY) / 64)).map {
            rowColor(context, y: $0, xs: xs)
        }
        guard !rows.isEmpty else { throw AutospeakError.invalidGeometry("No sample rows") }
        let luminance = rows.map(\.relativeLuminance)
        return (median(rows), luminance.max()! - luminance.min()! > 5 / 255.0 ? .verticalGradientClone : .flatSolidColor)
    }

    private struct PlaceholderInk {
        let bounds: CGRect
        let color: RGBA8Color
    }

    /// Measure the visible placeholder against each scanline's clean background.
    /// AX supplies the editable area in these apps, with the surrounding buttons outside it.
    private func measureInk(_ image: CGContext, box: CGRect, left: CGFloat, background: RGBA8Color,
                            lineHeight: CGFloat, uniformBackground: Bool) -> PlaceholderInk? {
        guard image.width >= 40, image.height >= 10, image.height <= 512 else { return nil }
        let ctx = image
        let sx = CGFloat(image.width) / box.width, sy = CGFloat(image.height) / box.height
        let x0 = max(0, min(image.width - 1, Int((left * sx).rounded())))
        let sample = (image.width * 7 / 10)..<(image.width * 9 / 10)
        // A group name can reach the last column of the editable area.
        let end = image.width
        guard end > x0 else { return nil }
        var minX = end, maxX = x0, minY = image.height, maxY = 0
        // The channel name can contain emoji and taller glyphs. Estimate color
        // from the leading placeholder word, away from the blinking caret.
        let colorStart = x0 + Int(ceil(2 * sx))
        let colorEnd = x0 + Int(ceil(48 * sx))
        var counts = [Int](repeating: 0, count: 256)
        var offsets = [Int](repeating: 0, count: 256)
        var samples = 0
        let sign = background.relativeLuminance < 0.5 ? 1 : -1
        let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
        // A glass field can have a bright border at the ends of every row.
        // Only search for ink in the vertical band the text can occupy.
        let margin = max(0, (image.height - Int(ceil(lineHeight * sy))) / 2)
        for y in margin..<(image.height - margin) {
            let base = uniformBackground ? background : rowColor(ctx, y: y, xs: sample)
            let row = bytes + y * ctx.bytesPerRow
            for x in x0..<end {
                let p = row + x * 4
                if p[0] == base.r && p[1] == base.g && p[2] == base.b { continue }
                let delta = sign * (Int(p[0]) + Int(p[1]) + Int(p[2]) - Int(base.r) - Int(base.g) - Int(base.b)) / 3
                // On solid padding even faint antialiasing and dark emoji
                // belong to the mask. Only the leading label supplies its color.
                guard uniformBackground || delta >= 6 else { continue }
                minX = min(x, minX); maxX = max(x, maxX)
                minY = min(y, minY); maxY = max(y, maxY)
                if x >= colorStart && x < colorEnd && delta >= 6 {
                    samples += 1
                    counts[delta] += 1
                    offsets[delta] = y * ctx.bytesPerRow + x * 4
                }
            }
        }
        guard samples >= 16, CGFloat(minX - x0) / sx <= 10, maxX - minX > 8,
              CGFloat(maxY - minY + 1) / sy < max(30, lineHeight + 1) else { return nil }
        var target = samples * 9 / 10
        var index = 0
        while index < 255 && target >= counts[index] {
            target -= counts[index]
            index += 1
        }
        let pixel = bytes + offsets[index]
        let color = RGBA8Color(r: pixel[0], g: pixel[1], b: pixel[2])
        let bounds = CGRect(x: CGFloat(minX) / sx, y: box.height - CGFloat(maxY + 1) / sy,
                            width: CGFloat(maxX + 1 - minX) / sx, height: CGFloat(maxY + 1 - minY) / sy)
        return PlaceholderInk(bounds: bounds, color: color)
    }

    public func buildRenderPlan(
        snapshot: FocusedComposerSnapshot,
        app: SupportedChatApp,
        profile: ComposerVisualProfile? = nil,
        displays: [DisplayDescriptor],
        composerPatchImage: CGImage? = nil,
        tabHintEnabled: Bool = true,
        reusingPlaceholder reference: GhostOverlayRenderPlan? = nil
    ) throws -> GhostOverlayRenderPlan {
        let p = profile ?? .defaultProfile(for: app)
        let box = snapshot.inputFrameAX
        guard CoordinateConverter.usable(box), box.width >= 40, box.height >= 14,
              let primary = displays.first(where: { $0.isPrimary }),
              let display = CoordinateConverter.display(containingAXRect: box, in: displays),
              display.scaleFactor.isFinite, display.scaleFactor > 0, display.scaleFactor <= 8,
              [p.leadingTextInset, p.trailingIconInset, p.verticalInset, p.placeholderMaskWidth,
               p.caretClearance, p.featherWidth, p.fontSize, p.ghostTextAlpha].allSatisfy(\.isFinite)
        else { throw AutospeakError.invalidGeometry("Unusable composer or display") }
        let continuing = !snapshot.isEmpty
        guard !continuing || (snapshot.canSuggestInline && snapshot.caretFrameAX != nil) else {
            throw AutospeakError.invalidGeometry("Draft position unavailable")
        }
        let compact = (app == .messages && snapshot.axRole == "AXTextField")
            || ((app == .instagram || app == .discord) && snapshot.axRole == "AXTextArea"
                && (continuing || (snapshot.caretFrameAX.map { $0.minX - box.minX < 12 } ?? true)))
        var left = min(box.width / 3, max(0, p.leadingTextInset))
        var right = box.width - min(max(0, p.trailingIconInset), box.width * 0.75)
        if compact || continuing {
            // The web editors' insertion bar is one point wide, even when AX has no
            // range for the empty field. Keep both Retina pixels transparent.
            switch app {
            case .messages: left = 5
            case .discord, .instagram: left = 1
            default: left = 1 / display.scaleFactor
            }
            right = box.width - 2
            if !continuing, let caret = snapshot.caretFrameAX, box.insetBy(dx: -1, dy: -1).contains(caret) {
                // Messages reports a zero-width position for a two-point insertion bar.
                let clearance: CGFloat = app == .messages && caret.width == 0 ? 1.5 : 1 / display.scaleFactor
                left = max(left, ceil((caret.maxX - box.minX + clearance) * display.scaleFactor) / display.scaleFactor)
            }
        }
        if continuing, let caret = snapshot.caretFrameAX {
            guard caret.height >= 5, caret.minX >= box.minX, caret.maxX < box.maxX,
                  caret.midY >= box.minY, caret.midY <= box.maxY else {
                throw AutospeakError.invalidGeometry("Caret outside composer")
            }
            left = ceil((caret.maxX - box.minX) * display.scaleFactor) / display.scaleFactor + 1
        } else if !compact, let caret = snapshot.caretFrameAX, box.contains(caret) {
            left = max(left, caret.maxX - box.minX + max(0, p.caretClearance))
        }
        // The backing bitmap rounds its width up. A fractional clip can paint
        // part of the last caret pixel or the first pixel of a side control.
        let backingX = ceil(box.width * display.scaleFactor) / box.width
        left = ceil(left * backingX) / backingX
        right = floor(right * backingX) / backingX
        guard right > left else { throw AutospeakError.invalidGeometry("No space after caret") }
        // Web contenteditables may expose only the text line as their AX bounds.
        let inset = min(max(0, p.verticalInset), max(0, (box.height - p.fontSize - 2) / 2))
        var text = CGRect(x: left, y: inset, width: right - left, height: box.height - 2 * inset)
        var mask = text
        mask.size.width = min(text.width, max(0, p.placeholderMaskWidth))
        var color = RGBA8Color(r: 34, g: 35, b: 39)
        var strategy = p.strategy
        var fontSize = max(1, p.fontSize)
        var baseline: CGFloat?
        var nativeColor: RGBA8Color?
        let placeholder = reference.flatMap { prior -> GhostOverlayRenderPlan? in
            guard continuing, prior.app == app, prior.scaleFactor == display.scaleFactor,
                  !prior.maskRectLocal.isEmpty, prior.fontSize.isFinite, (1...256).contains(prior.fontSize) else { return nil }
            return prior
        }
        var lineBox = box.height
        if compact {
            // A wrapped draft ends on the last line. Its center includes
            // the same bottom padding as the original single-line editor.
            // The earlier capture may predate a zoom or text-size change.
            if continuing, let caret = snapshot.caretFrameAX, caret.midY - box.midY > caret.height / 4 {
                lineBox = max(caret.height, 2 * (box.maxY - caret.midY))
            } else if (app == .discord || app == .instagram), let placeholder, let caret = snapshot.caretFrameAX {
                // Chromium sometimes centers the reported caret in the whole
                // box. Use the original field height, since rounding the font
                // before counting lines accumulates error at fractional zoom.
                let original = placeholder.overlayFrameAppKit.height
                let step = app == .discord ? original * 22 / 56 : original
                let extra = ((box.height - original) / step).rounded()
                let tolerance = 1 / display.scaleFactor
                if original.isFinite, original > 0, caret.height <= step + tolerance,
                   extra >= 1, abs(box.height - original - extra * step) <= tolerance {
                    lineBox = original
                }
            }
            switch app {
            case .messages: fontSize = min(19, max(11, lineBox * 0.405))
            case .instagram:
                // Chrome scales the 15 pt font and 19 pt line together. Ink
                // height changes with the caret and the letters in the field.
                fontSize = min(30, max(10, (lineBox * 15 / 19 * 4).rounded() / 4))
                // The web editor exposes the line itself. A fixed five-point
                // inset cuts off tall glyphs when the browser is zoomed.
                text.origin.y = 0
                text.size.height = box.height
            case .discord:
                fontSize = min(32, max(12, (lineBox * 16 / 56 * 2).rounded() / 2))
            default: break
            }
        }
        if let placeholder {
            color = placeholder.sampledBackgroundColor
            nativeColor = placeholder.ghostTextColor
        } else if let image = composerPatchImage {
            let sx = CGFloat(image.width) / box.width
            let sy = CGFloat(image.height) / box.height
            let start = min(left + text.width * 0.8, max(mask.maxX, left + text.width * 0.55))
            let region = CGRect(
                x: start * sx, y: (inset + text.height * 0.08) * sy,
                width: (left + text.width * 0.88 - start) * sx, height: text.height * 0.84 * sy
            )
            let sampled = try pixels(image)
            // A long Discord name may fill even the usual background sample.
            // Check the padding above and below the line before sampling through it.
            var uniformBackground = false
            if !continuing, app == .discord, box.height >= fontSize * 1.8 {
                // Some AX frames include the toolbar. Keep both the sample
                // and the fallback mask inside the editable portion of those.
                let first = min(image.width - 1, Int((left + text.width * 0.1) * sx))
                let last = min(image.width, max(first + 1, Int((right - text.width * 0.1) * sx)))
                let padding = image.height / 8
                let upper = rowColor(sampled, y: padding, xs: first..<last)
                let lower = rowColor(sampled, y: image.height - 1 - padding, xs: first..<last)
                if upper == lower {
                    color = upper
                    strategy = .flatSolidColor
                    uniformBackground = true
                    mask.size.width = (compact ? box.width : right) - left
                }
            }
            if !uniformBackground {
                (color, strategy) = try sampleInteriorBackground(sampled, in: region)
            }
            if compact, !continuing, let ink = measureInk(sampled, box: box, left: left, background: color,
                                                         lineHeight: uniformBackground ? fontSize * 1.8 : fontSize * 1.4,
                                                         uniformBackground: uniformBackground) {
                let pixel = 1 / display.scaleFactor
                let end = min(app == .discord ? box.width : right, ink.bounds.maxX + 2)
                let bottom = max(0, ink.bounds.minY - pixel)
                mask = CGRect(x: left, y: bottom, width: end - left,
                              height: min(box.height, ink.bounds.maxY + pixel) - bottom)
                nativeColor = ink.color
                if app == .messages { strategy = .verticalGradientClone }
            }
        }
        if continuing, let caret = snapshot.caretFrameAX {
            mask = .zero
            let center = box.maxY - caret.midY
            let height = compact && app == .instagram ? lineBox : min(lineBox, max(caret.height, fontSize + 5))
            text.origin.y = max(0, min(box.height - height, center - height * 0.5))
            text.size.height = height
        } else if compact && app == .messages && text.width >= 2 {
            // Keep a pixel between the wider insertion bar and the first glyph
            // without moving the mask away from the original placeholder.
            let gap = min(1, 1 / display.scaleFactor)
            text.origin.x += gap
            text.size.width -= gap
        }
        if app == .discord {
            baseline = ((text.midY - fontSize * 5.5 / 16) * display.scaleFactor).rounded() / display.scaleFactor
        } else if compact, app == .instagram {
            // A capital with an accent can reach 0.95 em above the baseline.
            // Reserve that space before rounding the line to a backing pixel.
            let centered = text.midY - fontSize * 0.30
            let top = text.maxY - fontSize * 0.95
            baseline = (min(centered, top) * display.scaleFactor).rounded() / display.scaleFactor
        } else if compact, app == .messages {
            baseline = ((text.midY - fontSize * 0.36) * display.scaleFactor).rounded() / display.scaleFactor
        }
        let gray: UInt8 = color.relativeLuminance < 0.5 ? 225 : 48
        let blue = app == .discord && gray == 225 ? UInt8(242) : gray
        return GhostOverlayRenderPlan(
            overlayFrameAppKit: CoordinateConverter.axToAppKit(rect: box, primaryHeight: primary.appKitFrame.height),
            textRectLocal: text,
            maskRectLocal: mask,
            scaleFactor: display.scaleFactor,
            strategy: strategy,
            sampledBackgroundColor: color,
            ghostTextColor: nativeColor ?? RGBA8Color(r: gray, g: gray, b: blue, a: UInt8((255 * min(1, max(0, p.ghostTextAlpha))).rounded())),
            fontSize: fontSize,
            featherWidth: compact ? 0 : max(0, p.featherWidth),
            baseline: baseline,
            app: app,
            showsTabHint: tabHintEnabled && snapshot.hasKeyboardFocus
        )
    }

    public func renderOverlayImage(plan: GhostOverlayRenderPlan, ghostText: String, composerPatchImage: CGImage? = nil) throws -> CGImage {
        try renderOverlayImageDetailed(plan: plan, ghostText: ghostText, composerPatchImage: composerPatchImage).image
    }

    public func renderOverlayImageDetailed(
        plan: GhostOverlayRenderPlan,
        ghostText: String,
        composerPatchImage: CGImage? = nil,
        maxCharacters: Int = .max
    ) throws -> RenderedGhostOverlay {
        let input = try prepareOverlay(plan: plan, composerPatchImage: composerPatchImage)
        return try renderOverlayImageDetailed(input, ghostText: ghostText, maxCharacters: maxCharacters)
    }

    /// Validated geometry and just the background colors that can affect the mask.
    /// Comparing these inputs avoids drawing a second bitmap for a blinking caret.
    public struct OverlayInput: Equatable, Sendable {
        public let plan: GhostOverlayRenderPlan
        fileprivate let width: Int
        fileprivate let height: Int
        fileprivate let text: CGRect
        fileprivate let mask: CGRect
        fileprivate struct Row: Equatable, Sendable {
            let y: Int
            let color: RGBA8Color
        }
        fileprivate let gradient: [Row]?
    }

    public func prepareOverlay(plan: GhostOverlayRenderPlan, composerPatchImage: CGImage?) throws -> OverlayInput {
        // Strictly validate all caller-supplied public plan geometry before any integer conversion or Range construction.
        let size = plan.overlayFrameAppKit.size
        guard CoordinateConverter.usable(plan.overlayFrameAppKit),
              plan.scaleFactor.isFinite, plan.scaleFactor > 0, plan.scaleFactor <= 8,
              plan.fontSize.isFinite, plan.fontSize > 0, plan.fontSize <= 256,
              plan.featherWidth.isFinite, plan.featherWidth >= 0,
              size.width <= 16_384, size.height <= 16_384
        else { throw AutospeakError.invalidGeometry("Invalid overlay render plan") }

        let scaledW = ceil(size.width * plan.scaleFactor)
        let scaledH = ceil(size.height * plan.scaleFactor)
        guard scaledW.isFinite, scaledH.isFinite,
              let w = Int(exactly: scaledW), let h = Int(exactly: scaledH),
              w > 0, h > 0, w <= 64_000_000 / h
        else { throw AutospeakError.invalidGeometry("Invalid overlay pixel dimensions") }

        let localBounds = CGRect(origin: .zero, size: size)
        guard CoordinateConverter.usable(plan.textRectLocal) else {
            throw AutospeakError.invalidGeometry("Invalid text rectangle")
        }
        let rect = plan.textRectLocal.intersection(localBounds)
        guard CoordinateConverter.usable(rect) else {
            throw AutospeakError.invalidGeometry("Text rectangle outside overlay bounds")
        }
        let mask: CGRect
        if CoordinateConverter.usable(plan.maskRectLocal) {
            mask = plan.maskRectLocal.intersection(localBounds)
        } else {
            mask = .null
        }

        var gradient: [OverlayInput.Row]?
        if CoordinateConverter.usable(mask), plan.strategy == .verticalGradientClone,
           let image = composerPatchImage, image.width > 0, image.height > 0 {
            let ratio = CGFloat(image.width) / size.width
            let stop = min(image.width, max(1, Int(floor(rect.maxX * ratio))))
            let start = max(0, min(Int(ceil(mask.maxX * ratio)), stop - min(stop, 20)))
            let end = min(stop, start + 20)
            // Convert just one clean strip of the field into sRGB.
            let source = try bitmap(end - start, image.height)
            source.draw(image, in: CGRect(x: -start, y: 0, width: image.width, height: image.height))
            let sy = CGFloat(h) / size.height
            var rows = [OverlayInput.Row]()
            for y in 0..<h {
                let localY = size.height - (CGFloat(y) + 0.5) / sy
                guard localY >= mask.minY, localY < mask.maxY else { continue }
                let srcY = max(0, min(image.height - 1, Int((CGFloat(y) + 0.5) / CGFloat(h) * CGFloat(image.height))))
                let color = rowColor(source, y: srcY, xs: 0..<source.width)
                // The feather determines opacity, independently of the source.
                rows.append(.init(y: y, color: .init(r: color.r, g: color.g, b: color.b)))
            }
            gradient = rows
        }
        return .init(plan: plan, width: w, height: h, text: rect, mask: mask, gradient: gradient)
    }

    public func renderOverlayImageDetailed(
        _ input: OverlayInput,
        ghostText: String,
        maxCharacters: Int = .max
    ) throws -> RenderedGhostOverlay {
        let plan = input.plan, size = plan.overlayFrameAppKit.size
        let w = input.width, h = input.height, rect = input.text, mask = input.mask
        let ctx = try bitmap(w, h)
        let sx = CGFloat(w) / size.width, sy = CGFloat(h) / size.height
        ctx.scaleBy(x: sx, y: sy)
        if let gradient = input.gradient {
            let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
            let xStart = max(0, min(w, Int(floor(mask.minX * sx))))
            let xEnd = max(0, min(w, Int(ceil(mask.maxX * sx))))
            // All rows use the same edge weights.
            for x in xStart..<xEnd {
                let localX = (CGFloat(x) + 0.5) / sx
                let distance = min(localX - mask.minX, mask.maxX - localX)
                guard distance >= 0 else { continue }
                let alpha: CGFloat = distance >= plan.featherWidth ? 1 : (1 - cos(.pi * (distance / plan.featherWidth))) / 2
                for sample in gradient {
                    let pixel = bytes + sample.y * ctx.bytesPerRow + x * 4
                    if alpha == 1 {
                        pixel[0] = sample.color.r
                        pixel[1] = sample.color.g
                        pixel[2] = sample.color.b
                        pixel[3] = 255
                    } else {
                        pixel[0] = UInt8((CGFloat(sample.color.r) * alpha).rounded())
                        pixel[1] = UInt8((CGFloat(sample.color.g) * alpha).rounded())
                        pixel[2] = UInt8((CGFloat(sample.color.b) * alpha).rounded())
                        pixel[3] = UInt8((255 * alpha).rounded())
                    }
                }
            }
        } else if CoordinateConverter.usable(mask) {
            let c = plan.sampledBackgroundColor
            ctx.setFillColor(CGColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1))
            ctx.fill(mask)
        }

        ctx.clip(to: rect)
        let attrs: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): ComposerTypography.font(for: plan),
            .init(kCTForegroundColorAttributeName as String): plan.ghostTextColor.cgColor
        ]
        typealias FittedLine = (line: CTLine, x: CGFloat, end: CGFloat)
        func fit(_ string: String) -> FittedLine? {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
            let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            guard advance <= rect.width else { return nil }
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            var x = rect.minX
            var end = x + advance
            if CoordinateConverter.usable(ink) {
                // A fallback font can paint beyond its advance. Keep the full
                // advance for color emoji, which may have no outline at all.
                if ink.minX < 0 {
                    x += ceil(-ink.minX * sx) / sx
                } else if !mask.isNull, rect.minX == 1, string.first?.isASCII == true,
                          plan.app == .instagram || (plan.app == .discord && sx >= 2) {
                    x -= min(plan.app == .discord ? 1 / sx : 1, floor(ink.minX * sx) / sx)
                }
                end = max(end, x + max(advance, ink.maxX))
            }
            guard end <= rect.maxX else { return nil }
            return (line, x, end)
        }
        func truncatedPrefix(_ string: String) -> FittedLine? {
            // Shape the logical prefix with its ellipsis. Cutting a visual
            // run can retain the wrong end of bidi text or split a cluster.
            let boundaries = Array(string.indices)
            var low = 0, high = boundaries.count
            var best: FittedLine?
            while low < high {
                let mid = low + (high - low) / 2
                if let candidate = fit(String(string[..<boundaries[mid]]) + "…") {
                    best = candidate
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return best
        }
        func tabHint(after end: CGFloat) -> TabHint.Layout? {
            // Fit height to the actual backing rows. At fractional scales
            // the minimum key height can round just below 14 points, so
            // retry on whole points with the same space and gap checks.
            TabHint.layout(after: end, in: rect, scale: sy)
                ?? TabHint.layout(after: end, in: rect, scale: 1)
        }
        let clean = DraftCompletion.cleanInsertion(ghostText, continuing: mask.isNull)
        var wasTruncated = !clean.isEmpty && maxCharacters <= 0
        var didDrawText = false
        var tabHintFrame: CGRect?
        if !clean.isEmpty, maxCharacters > 0 {
            // Count composed characters before shaping, keeping the default
            // unlimited path free of an extra traversal or string copy.
            let prefix = maxCharacters == .max ? clean[...] : clean.prefix(maxCharacters)
            let exceedsLimit = prefix.endIndex != clean.endIndex
            let text = exceedsLimit ? String(prefix) : clean
            let full = exceedsLimit ? nil : fit(text)
            wasTruncated = exceedsLimit || full == nil
            let ellipsized = exceedsLimit ? fit(text + "…") : nil
            if let visible = full ?? ellipsized ?? truncatedPrefix(text) {
                var ascent: CGFloat = 0, descent: CGFloat = 0
                _ = CTLineGetTypographicBounds(visible.line, &ascent, &descent, nil)
                let baseline = plan.baseline.flatMap { $0.isFinite && $0 > rect.minY && $0 < rect.maxY ? $0 : nil }
                    ?? rect.midY - (ascent - descent) / 2
                ctx.textPosition = CGPoint(x: visible.x, y: (baseline * sy).rounded() / sy)
                // Core Graphics can thicken strokes on the opaque mask while
                // drawing lighter text over a transparent draft. Match the web
                // editor's grayscale antialiasing in both cases.
                if plan.app == .discord { ctx.setAllowsFontSmoothing(false) }
                CTLineDraw(visible.line, ctx)
                if plan.app == .discord { ctx.setAllowsFontSmoothing(true) }
                didDrawText = true
                if plan.showsTabHint, !wasTruncated, let hint = tabHint(after: visible.end) {
                    ctx.textMatrix = .identity
                    TabHint.draw(hint, in: ctx, background: plan.sampledBackgroundColor, scale: sy)
                    tabHintFrame = hint.frame
                }
            }
        }
        guard let result = ctx.makeImage() else { throw AutospeakError.invalidGeometry("Overlay image unavailable") }
        return RenderedGhostOverlay(image: result, wasTruncated: wasTruncated, didDrawText: didDrawText,
                                    tabHintFrame: tabHintFrame)
    }

    public func compositeOverlay(_ overlay: CGImage, onto scene: CGImage, at origin: CGPoint) throws -> CGImage {
        let ctx = try pixels(scene)
        ctx.draw(
            overlay,
            in: CGRect(
                x: origin.x, y: CGFloat(scene.height - overlay.height) - origin.y,
                width: CGFloat(overlay.width), height: CGFloat(overlay.height)
            )
        )
        guard let result = ctx.makeImage() else { throw AutospeakError.invalidGeometry("Composite unavailable") }
        return result
    }
}
