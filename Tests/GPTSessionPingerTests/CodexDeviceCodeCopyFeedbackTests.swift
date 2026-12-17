import XCTest
@testable import GPTTrackerFeature

final class CodexDeviceCodeCopyFeedbackTests: XCTestCase {
    func testCopyPassesOriginalCodeWithoutNormalization() {
        var feedback = CodexDeviceCodeCopyFeedback()
        let original = " WxyZ-0123 "
        var written: String?
        let copied = feedback.copy(original) { written = $0; return true }
        XCTAssertTrue(copied)
        XCTAssertEqual(written, original)
        XCTAssertTrue(feedback.isCopied(original))
        XCTAssertFalse(feedback.isCopied("NEW1-2345"))
        feedback.reset()
        XCTAssertFalse(feedback.isCopied(original))
    }

    func testFailedClipboardWriteClearsFeedback() {
        var feedback = CodexDeviceCodeCopyFeedback()
        XCTAssertTrue(feedback.copy("WXYZ-0123") { _ in true })
        XCTAssertFalse(feedback.copy("WXYZ-0123") { _ in false })
        XCTAssertFalse(feedback.isCopied("WXYZ-0123"))
    }
}
