import AppKit
import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewStatusItemDismissalTests: XCTestCase {
    func testStatusItemClickStaysWithButtonAction() {
        // Disambiguate the button and panel even on a display to the left of the primary.
        let button = NSRect(x: -780, y: 995, width: 64, height: 24)
        let panel = NSRect(x: -920, y: 735, width: 360, height: 255)
        XCTAssertFalse(RustPreviewStatusItemController.shouldDismiss(
            at: NSPoint(x: -749, y: 1006), panelFrame: panel, buttonFrame: button))
    }

    func testAStatusActionFromTheDismissingPressDoesNotReopen() {
        XCTAssertTrue(RustPreviewStatusItemController.sameMouseDown(20, 20))
        XCTAssertTrue(RustPreviewStatusItemController.sameMouseDown(20.001, 20))
        XCTAssertFalse(RustPreviewStatusItemController.sameMouseDown(20.04, 20))
        XCTAssertFalse(RustPreviewStatusItemController.sameMouseDown(nil, 20))
    }

    func testOnlyOutsideClicksDismiss() {
        let button = NSRect(x: 210, y: 900, width: 65, height: 24)
        let panel = NSRect(x: 80, y: 650, width: 360, height: 245)
        XCTAssertFalse(RustPreviewStatusItemController.shouldDismiss(
            at: NSPoint(x: 160, y: 820), panelFrame: panel, buttonFrame: button))
        XCTAssertTrue(RustPreviewStatusItemController.shouldDismiss(
            at: NSPoint(x: 479, y: 820), panelFrame: panel, buttonFrame: button))
    }
}
