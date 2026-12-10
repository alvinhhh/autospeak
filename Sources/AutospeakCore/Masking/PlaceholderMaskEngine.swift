import CoreGraphics
import CoreText
import Foundation

public struct RenderedGhostOverlay: Sendable {
    public let image: CGImage
    public let wasTruncated: Bool
    public let didDrawText: Bool

    public init(image: CGImage, wasTruncated: Bool, didDrawText: Bool) {
        self.image = image
        self.wasTruncated = wasTruncated
        self.didDrawText = didDrawText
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
        return median(stride(from: xs.lowerBound, to: xs.upperBound, by: max(1, xs.count / 48)).map { x in
            let p = bytes + x * 4
            func straight(_ c: UInt8) -> UInt8 { UInt8(clamping: Int(c) * 255 / max(1, Int(p[3]))) }
            return RGBA8Color(r: straight(p[0]), g: straight(p[1]), b: straight(p[2]), a: p[3])
        })
    }

    /// Sample rectangle uses top-left image pixels.
    public func sampleInteriorBackground(_ image: CGImage, in region: CGRect) throws -> (color: RGBA8Color, strategy: MaskingStrategy) {
        let clip = region.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard CoordinateConverter.usable(clip) else { throw AutospeakError.invalidGeometry("Empty sample region") }
        let context = try pixels(image)
        let minX = max(0, Int(floor(clip.minX)))
        let maxX = min(image.width, Int(ceil(clip.maxX)))
        let minY = max(0, Int(floor(clip.minY)))
        let maxY = min(image.height, Int(ceil(clip.maxY)))
        guard minX < maxX, minY < maxY else { throw AutospeakError.invalidGeometry("Empty sample pixel range") }
        let xs = minX..<maxX
        let rows = stride(from: minY, to: maxY, by: max(1, (maxY - minY) / 64)).map {
            rowColor(context, y: $0, xs: xs)
        }
        guard !rows.isEmpty else { throw AutospeakError.invalidGeometry("No sample rows") }
        let luminance = rows.map(\.relativeLuminance)
        return (median(rows), luminance.max()! - luminance.min()! > 5 / 255.0 ? .verticalGradientClone : .flatSolidColor)
    }

    public func buildRenderPlan(
        snapshot: FocusedComposerSnapshot,
        app: SupportedChatApp,
        profile: ComposerVisualProfile? = nil,
        displays: [DisplayDescriptor],
        composerPatchImage: CGImage? = nil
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
        var left = min(box.width / 3, max(0, p.leadingTextInset))
        let right = box.width - min(max(0, p.trailingIconInset), box.width * 0.75)
        if let caret = snapshot.caretFrameAX, box.contains(caret) {
            left = max(left, caret.maxX - box.minX + max(0, p.caretClearance))
        }
        guard right > left else { throw AutospeakError.invalidGeometry("No space after caret") }
        // Web contenteditables may expose only the text line as their AX bounds.
        let inset = min(max(0, p.verticalInset), max(0, (box.height - p.fontSize - 2) / 2))
        let text = CGRect(x: left, y: inset, width: right - left, height: box.height - 2 * inset)
        var mask = text
        mask.size.width = min(text.width, max(0, p.placeholderMaskWidth))
        var color = RGBA8Color(r: 34, g: 35, b: 39)
        var strategy = p.strategy
        if let image = composerPatchImage {
            let sx = CGFloat(image.width) / box.width
            let sy = CGFloat(image.height) / box.height
            let start = min(left + text.width * 0.8, max(mask.maxX, left + text.width * 0.55))
            let region = CGRect(
                x: start * sx, y: (inset + text.height * 0.08) * sy,
                width: (left + text.width * 0.88 - start) * sx, height: text.height * 0.84 * sy
            )
            (color, strategy) = try sampleInteriorBackground(image, in: region)
        }
        let gray: UInt8 = color.relativeLuminance < 0.5 ? 225 : 48
        return GhostOverlayRenderPlan(
            overlayFrameAppKit: CoordinateConverter.axToAppKit(rect: box, primaryHeight: primary.appKitFrame.height),
            textRectLocal: text,
            maskRectLocal: mask,
            scaleFactor: display.scaleFactor,
            strategy: strategy,
            sampledBackgroundColor: color,
            ghostTextColor: RGBA8Color(r: gray, g: gray, b: gray, a: UInt8((255 * min(1, max(0, p.ghostTextAlpha))).rounded())),
            fontSize: max(1, p.fontSize),
            featherWidth: max(0, p.featherWidth)
        )
    }

    public func renderOverlayImage(plan: GhostOverlayRenderPlan, ghostText: String, composerPatchImage: CGImage? = nil) throws -> CGImage {
        try renderOverlayImageDetailed(plan: plan, ghostText: ghostText, composerPatchImage: composerPatchImage).image
    }

    public func renderOverlayImageDetailed(
        plan: GhostOverlayRenderPlan,
        ghostText: String,
        composerPatchImage: CGImage? = nil
    ) throws -> RenderedGhostOverlay {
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
              w > 0, h > 0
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

        let ctx = try bitmap(w, h)
        let sx = CGFloat(w) / size.width, sy = CGFloat(h) / size.height
        ctx.scaleBy(x: sx, y: sy)

        if !mask.isNull && CoordinateConverter.usable(mask) {
            if plan.strategy == .verticalGradientClone, let image = composerPatchImage, image.width > 0, image.height > 0 {
                let source = try pixels(image)
                let ratio = CGFloat(image.width) / size.width
                let stop = min(image.width, max(1, Int(floor(rect.maxX * ratio))))
                let start = max(0, min(Int(ceil(mask.maxX * ratio)), stop - min(stop, 20)))
                let end = min(stop, start + 20)
                if start < end {
                    let xs = start..<end
                    let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
                    let xStart = max(0, min(w, Int(floor(mask.minX * sx))))
                    let xEnd = max(0, min(w, Int(ceil(mask.maxX * sx))))
                    if xStart < xEnd {
                        for y in 0..<h {
                            let localY = size.height - (CGFloat(y) + 0.5) / sy
                            guard localY >= mask.minY, localY < mask.maxY else { continue }
                            let srcY = max(0, min(image.height - 1, Int((CGFloat(y) + 0.5) / CGFloat(h) * CGFloat(image.height))))
                            let color = rowColor(source, y: srcY, xs: xs)
                            for x in xStart..<xEnd {
                                let localX = (CGFloat(x) + 0.5) / sx
                                let distance = min(localX - mask.minX, mask.maxX - localX)
                                guard distance >= 0 else { continue }
                                let fraction = plan.featherWidth > 0 ? min(1, distance / plan.featherWidth) : 1
                                let alpha = (1 - cos(.pi * fraction)) / 2
                                let pixel = bytes + y * ctx.bytesPerRow + x * 4
                                for (i, c) in [color.r, color.g, color.b, UInt8(255)].enumerated() {
                                    pixel[i] = UInt8((CGFloat(c) * alpha).rounded())
                                }
                            }
                        }
                    }
                }
            } else {
                let c = plan.sampledBackgroundColor
                ctx.setFillColor(CGColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1))
                ctx.fill(mask)
            }
        }

        ctx.clip(to: rect)
        let attrs: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.system, plan.fontSize, nil)!,
            .init(kCTForegroundColorAttributeName as String): plan.ghostTextColor.cgColor
        ]
        func makeLine(_ string: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
        }
        let clean = PromptSanitizer.sanitizeSingleLinePreserveEmoji(ghostText)
        var wasTruncated = false
        var didDrawText = false
        if !clean.isEmpty {
            let full = makeLine(clean)
            let fullWidth = CTLineGetTypographicBounds(full, nil, nil, nil)
            // Use the EXACT same zero-slack width threshold for drawing and keyboard acceptance eligibility.
            wasTruncated = fullWidth > Double(rect.width)
            let lineToDraw: CTLine? = wasTruncated
                ? CTLineCreateTruncatedLine(full, Double(rect.width), .end, makeLine("…"))
                : full
            if let visible = lineToDraw {
                var ascent: CGFloat = 0, descent: CGFloat = 0
                _ = CTLineGetTypographicBounds(visible, &ascent, &descent, nil)
                ctx.textPosition = CGPoint(x: rect.minX, y: rect.midY - (ascent - descent) / 2)
                CTLineDraw(visible, ctx)
                didDrawText = true
            }
        }
        guard let result = ctx.makeImage() else { throw AutospeakError.invalidGeometry("Overlay image unavailable") }
        return RenderedGhostOverlay(image: result, wasTruncated: wasTruncated, didDrawText: didDrawText)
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
