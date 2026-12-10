import XCTest
@testable import AutospeakCore

final class CoordinateConverterTests: XCTestCase {
    func testDisplayRoundTrips() {
        let origins = [CGPoint.zero, CGPoint(x: -100, y: 0), CGPoint(x: 100, y: 0),
                       CGPoint(x: 0, y: 100), CGPoint(x: 0, y: -100)]
        let displays = origins.enumerated().map { i, origin in
            DisplayDescriptor(id: UInt32(i), appKitFrame: CGRect(origin: origin, size: CGSize(width: 100, height: 100)),
                              scaleFactor: i.isMultiple(of: 2) ? 2 : 1, isPrimary: i == 0)
        }
        for d in displays {
            let frame = d.appKitFrame.insetBy(dx: 15, dy: 20)
            let ax = CoordinateConverter.appKitToAX(rect: frame, primaryHeight: 100)
            XCTAssertEqual(ax.origin.y, 100 - frame.maxY)
            XCTAssertEqual(CoordinateConverter.axToAppKit(rect: ax, primaryHeight: 100), frame)
            XCTAssertEqual(CoordinateConverter.display(containingAXRect: ax, in: displays), d)
        }
    }

    func testCrop() {
        let window = CGRect(x: -20, y: 50, width: 100, height: 50)
        func crop(_ r: CGRect) -> CGRect? {
            CoordinateConverter.windowRelativePixelRect(forAXRect: r, insideWindowAX: window, imageWidthPixels: 200, imageHeightPixels: 100)
        }
        XCTAssertEqual(crop(CGRect(x: -30, y: 60, width: 30, height: 90)), CGRect(x: 0, y: 20, width: 40, height: 80))
        XCTAssertNil(crop(.zero))
        XCTAssertNil(crop(CGRect(x: CGFloat.nan, y: 55, width: 5, height: 5)))
    }
}
