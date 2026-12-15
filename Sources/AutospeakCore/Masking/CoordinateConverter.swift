import CoreGraphics

public struct CoordinateConverter: Sendable {
    public static func axToAppKit(rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.origin.x, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    public static func appKitToAX(rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        axToAppKit(rect: rect, primaryHeight: primaryHeight)
    }

    public static func display(containingAXRect rect: CGRect, in displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        guard let primary = displays.first(where: { $0.isPrimary }) else { return nil }
        let frame = axToAppKit(rect: rect, primaryHeight: primary.appKitFrame.height)
        var best = primary
        var area: CGFloat = 0
        for display in displays {
            let overlap = display.appKitFrame.intersection(frame)
            if !overlap.isEmpty, overlap.width * overlap.height > area {
                best = display
                area = overlap.width * overlap.height
            }
        }
        return best
    }

    static func usable(_ rect: CGRect) -> Bool {
        !rect.isInfinite && rect.size.width > 0 && rect.size.height > 0 &&
        [rect.origin.x, rect.origin.y, rect.maxX, rect.maxY, rect.width, rect.height].allSatisfy(\.isFinite)
    }

    public static func windowRelativePixelRect(forAXRect targetAX: CGRect, insideWindowAX windowAX: CGRect,
                                               imageWidthPixels: Int, imageHeightPixels: Int) -> CGRect? {
        guard usable(targetAX), usable(windowAX), imageWidthPixels > 0, imageHeightPixels > 0 else { return nil }
        let rect = targetAX.intersection(windowAX)
        guard usable(rect) else { return nil }
        func pixel(_ value: CGFloat, _ start: CGFloat, _ extent: CGFloat, _ pixels: Int) -> CGFloat {
            // Compute the scale first so integral 1× and 2× coordinates stay
            // integral. Otherwise CGRect.integral can add a stray pixel.
            let scale = CGFloat(pixels) / extent
            let delta = value - start
            let position = scale.isFinite ? delta * scale : (delta / extent) * CGFloat(pixels)
            return min(CGFloat(pixels), max(0, position))
        }
        let x = pixel(rect.minX, windowAX.minX, windowAX.width, imageWidthPixels)
        let y = pixel(rect.minY, windowAX.minY, windowAX.height, imageHeightPixels)
        return CGRect(x: x, y: y, width: pixel(rect.maxX, windowAX.minX, windowAX.width, imageWidthPixels) - x,
                      height: pixel(rect.maxY, windowAX.minY, windowAX.height, imageHeightPixels) - y)
    }
}
