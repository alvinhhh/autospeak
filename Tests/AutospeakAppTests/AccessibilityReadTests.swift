import ApplicationServices
import AutospeakCore
import XCTest
@testable import AutospeakApp

final class AccessibilityReadTests: XCTestCase {
    func testInterruptedReadSuppressesFallbacksAndOnlyInvalidatesItsOwnResult() throws {
        for error in [AXError.cannotComplete, .invalidUIElement, .apiDisabled, .failure] {
            var calls = 0
            XCTAssertThrowsError(try AccessibilityRead.complete {
                XCTAssertFalse(AccessibilityRead.request { calls += 1; return error })
                XCTAssertNil(AccessibilityRead.batch(count: 1) { _ in calls += 1; return .success })
                XCTAssertFalse(AccessibilityRead.request { calls += 1; return .success })
                return "partial page"
            }) { error in
                guard case AutospeakError.captureUnavailable = error else { return XCTFail("Unexpected error") }
            }
            XCTAssertEqual(calls, 1)
            XCTAssertFalse(AccessibilityRead.interrupted)
            let fresh = try AccessibilityRead.complete { AccessibilityRead.request { .success } }
            XCTAssertTrue(fresh)
        }
    }

    func testInterruptedEditorValueDoesNotConfirmAnEmptyField() {
        XCTAssertThrowsError(try AccessibilityRead.complete {
            AccessibilityTracker.isEmptyEditor(1, bundleID: "com.apple.MobileSMS", url: nil,
                                               role: "AXTextArea", count: 0, placeholder: nil) { _, key in
                XCTAssertEqual(key, "AXValue")
                _ = AccessibilityRead.request { .cannotComplete }
                return nil
            }
        })
    }

    func testBatchDistinguishesMissingAttributesFromAnInterruptedSlot() throws {
        for status in [AXError.noValue, .attributeUnsupported, .notImplemented,
                       .cannotComplete, .failure, .invalidUIElement, .apiDisabled] {
            var error = status
            let marker = try XCTUnwrap(AXValueCreate(.axError, &error))
            var frame = CGRect(x: 25, y: 50, width: 300, height: 40)
            let bounds = try XCTUnwrap(AXValueCreate(.cgRect, &frame))
            func read() throws -> [Any]? {
                try AccessibilityRead.complete {
                    AccessibilityRead.batch(count: 4) { output in
                        output.pointee = ["AXGroup", marker, bounds, NSNull()] as CFArray
                        return .success
                    }
                }
            }
            if [.noValue, .attributeUnsupported, .notImplemented].contains(status) {
                XCTAssertEqual(try read()?.count, 4)
            } else {
                XCTAssertThrowsError(try read())
            }
        }
        XCTAssertThrowsError(try AccessibilityRead.complete {
            AccessibilityRead.batch(count: 2) { output in
                output.pointee = ["AXGroup"] as CFArray
                return .success
            }
        })
    }

    func testFocusWaitIsRestoredAfterSuccessAndFailureAndNeverAppliedToInsertion() {
        for success in [false, true] {
            var timeouts = [Float]()
            let result: Int? = AccessibilityRead.focusProbe(limited: true, setTimeout: {
                timeouts.append($0)
                return .success
            }) {
                XCTAssertEqual(timeouts, [0.2])
                return success ? 42 : nil
            }
            XCTAssertEqual(result, success ? 42 : nil)
            XCTAssertEqual(timeouts, [0.2, 0])
        }
        XCTAssertEqual(AccessibilityRead.focusProbe(limited: false, setTimeout: { _ in
            XCTFail("Insertion must use the app’s normal timeout")
            return .failure
        }) { 7 }, 7)
        XCTAssertEqual(AccessibilityRead.focusProbe(limited: true, setTimeout: { _ in .notImplemented }) { 8 }, 8)
    }
}
