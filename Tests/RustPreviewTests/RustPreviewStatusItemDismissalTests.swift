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

    func testMenuBarClickStaysWithButtonEvenIfAppKitPositionIsDifferent() {
        let screen = NSRect(x: -1200, y: 0, width: 1200, height: 900)
        let visible = NSRect(x: -1200, y: 0, width: 1200, height: 866)
        let menu = RustPreviewStatusItemController.menuBarRegion(screenFrame: screen, visibleFrame: visible, minimumHeight: 24)
        XCTAssertFalse(RustPreviewStatusItemController.shouldDismiss(
            at: NSPoint(x: 25, y: 150), alternatePoint: NSPoint(x: -650, y: 881),
            panelFrame: .zero, buttonFrame: nil, menuBars: [menu]))
    }

    @MainActor
    func testSecondActionClosesEvenWhenAppKitAlreadyHidThePanel() throws {
        let registry = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = RustPreviewAppModel(multiAccountStoreFile: .init(fileURL: registry), allowsLiveSignIn: false)
        let controller = RustPreviewStatusItemController()
        XCTAssertTrue(controller.install(model: model))
        controller.toggle()
        let panel = try XCTUnwrap(NSApp.windows.first(where: { $0.title == "Session Tracker Menu" }))
        XCTAssertTrue(controller.intendsPopupOpen)
        panel.orderOut(nil)
        XCTAssertFalse(panel.isVisible)
        controller.toggle()
        XCTAssertFalse(controller.intendsPopupOpen)
        XCTAssertFalse(panel.isVisible)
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
