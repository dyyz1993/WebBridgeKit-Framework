import XCTest
import UIKit
import WebKit
@testable import WebBridgeKit

/// `notes` delivery for `captureScreenshot` (build 186). The fixtures live in
/// `WebCaptureDeliveryTests`; this is the same suite, split to stay under the
/// file-length budget.
extension WebCaptureDeliveryTests {
    // MARK: - Notes (build 186)

    /// A host that only ever knew the 1.5.9 callback keeps today's answer
    /// exactly, plus the three fields every page can now read.
    @MainActor
    func testTheLegacyEditorAnswersWithoutNotes() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        handler.annotationEditor = { _, finish in finish(UIImage(cgImage: self.flatImage(width: 12, height: 6))) }

        let expectation = expectation(description: "delivered")
        handler.handle(body: ["params": ["format": "png"]]) { response in
            let payload = response as? [String: Any]
            XCTAssertEqual(payload?["width"] as? Int, 12)
            XCTAssertEqual((payload?["notes"] as? [Any])?.count, 0)
            XCTAssertTrue(payload?["merged"] is NSNull)
            XCTAssertTrue(payload?["original"] is NSNull)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(store.count, 1, "one picture, as before")
    }

    @MainActor
    private func deliverAnnotated(
        _ params: [String: Any],
        notes: [WebCaptureNote],
        original: UIImage?,
        timeout: TimeInterval = 5
    ) async throws -> [String: Any] {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        handler.annotatedEditor = { _, finish in
            finish(WebCaptureAnnotation(
                image: UIImage(cgImage: self.flatImage(width: 400, height: 200)),
                notes: notes, original: original
            ))
        }
        let delivered = expectation(description: "annotated capture delivered")
        var payload: [String: Any]?
        handler.handle(body: ["params": params]) { response in
            payload = response as? [String: Any]
            delivered.fulfill()
        }
        // The worker stages the images serially, then replies on the main queue.
        let outcome = await XCTWaiter.fulfillment(of: [delivered], timeout: timeout)
        return try XCTUnwrap(
            outcome == .completed ? payload : nil,
            "Expected a capture receipt within \(timeout)s, wait result \(outcome)"
        )
    }

    @MainActor
    func testTheAnnotatedEditorStagesTheMarkedTheComposedAndTheOriginalPicture() async throws {
        // Allow the existing five seconds per image for this three-blob path.
        let payload = try await deliverAnnotated(["format": "png"], notes: [
            WebCaptureNote(index: 1, text: "这里应该是「王小明」", center: CGPoint(x: 100, y: 100), imageSize: CGSize(width: 400, height: 200)),
            WebCaptureNote(index: 2, text: "   ", center: CGPoint(x: 300, y: 100), imageSize: CGSize(width: 400, height: 200))
        ], original: UIImage(cgImage: flatImage()), timeout: 3 * 5)

        XCTAssertEqual(payload["width"] as? Int, 400)
        XCTAssertEqual(payload["height"] as? Int, 200)
        XCTAssertEqual(payload["name"] as? String, "screenshot.png")

        let notes = try XCTUnwrap(payload["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.count, 1, "a note nobody wrote anything in stays off the page")
        XCTAssertEqual(notes.first?["index"] as? Int, 1)
        XCTAssertEqual(notes.first?["text"] as? String, "这里应该是「王小明」")
        XCTAssertEqual(notes.first?["x"] as? Double, 0.25)
        XCTAssertEqual(notes.first?["y"] as? Double, 0.5)

        let merged = try XCTUnwrap(payload["merged"] as? [String: Any])
        XCTAssertEqual(merged["name"] as? String, "screenshot-notes.png")
        XCTAssertEqual(merged["width"] as? Int, 400)
        // This fixture is a 1x image with exactly one non-blank, single-line note.
        let metrics = WebCaptureHandler.notesComposer.metrics
        let expectedHeight = 200 + metrics.titleHeight + metrics.listTopInset + metrics.lineHeight + metrics.bottomInset
        XCTAssertEqual(merged["height"] as? Int, Int(expectedHeight))
        XCTAssertTrue((merged["url"] as? String ?? "").hasPrefix("wbk-blob://"))

        let original = try XCTUnwrap(payload["original"] as? [String: Any])
        XCTAssertEqual(original["name"] as? String, "screenshot-original.png")
        XCTAssertEqual(original["width"] as? Int, 8)

        XCTAssertEqual(store.count, 3)
    }

    @MainActor
    func testNotesCoordinatesAreRoundedToFourDecimals() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        handler.annotatedEditor = { _, finish in
            finish(WebCaptureAnnotation(
                image: UIImage(cgImage: self.flatImage(width: 3, height: 3)),
                notes: [WebCaptureNote(index: 1, text: "x", center: CGPoint(x: 1, y: 2), imageSize: CGSize(width: 3, height: 3))],
                original: nil
            ))
        }
        let expectation = expectation(description: "delivered")
        var payload: [String: Any] = [:]
        handler.handle(body: ["params": ["format": "png", "notes": "separate"]]) { response in
            payload = (response as? [String: Any]) ?? [:]
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        let note = ((payload["notes"] as? [[String: Any]])?.first)
        XCTAssertEqual(note?["x"] as? Double ?? 0, 0.3333, accuracy: 0.00001)
        XCTAssertEqual(note?["y"] as? Double ?? 0, 0.6667, accuracy: 0.00001)
    }

    @MainActor
    func testSeparateModeSkipsTheComposedPicture() async throws {
        let payload = try await deliverAnnotated(["format": "png", "notes": "separate"], notes: [
            WebCaptureNote(index: 1, text: "a", x: 0.5, y: 0.5)
        ], original: UIImage(cgImage: flatImage()))
        XCTAssertEqual((payload["notes"] as? [Any])?.count, 1)
        XCTAssertTrue(payload["merged"] is NSNull)
        XCTAssertNotNil(payload["original"])
        XCTAssertEqual(store.count, 2, "marked + original")
    }

    @MainActor
    func testNoWrittenNoteMeansNothingToCompose() async throws {
        let payload = try await deliverAnnotated(["format": "png"], notes: [
            WebCaptureNote(index: 1, text: "", x: 0.5, y: 0.5)
        ], original: UIImage(cgImage: flatImage()))
        XCTAssertEqual((payload["notes"] as? [Any])?.count, 0)
        XCTAssertTrue(payload["merged"] is NSNull)
        XCTAssertNotNil(payload["original"])
        XCTAssertEqual(store.count, 2)
    }

    @MainActor
    func testNoneModeLeavesTheNumbersOnThePictureAndReturnsNothingElse() async throws {
        let payload = try await deliverAnnotated(["format": "png", "notes": "none"], notes: [
            WebCaptureNote(index: 1, text: "private", x: 0.5, y: 0.5)
        ], original: UIImage(cgImage: flatImage()))
        XCTAssertEqual((payload["notes"] as? [Any])?.count, 0)
        XCTAssertTrue(payload["merged"] is NSNull)
        XCTAssertTrue(payload["original"] is NSNull)
        XCTAssertEqual(store.count, 1, "only the marked picture")
    }

    @MainActor
    func testTheAnnotatedEditorWinsWhenAHostSetsBoth() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        var legacyCalls = 0
        handler.annotationEditor = { _, finish in legacyCalls += 1; finish(nil) }
        handler.annotatedEditor = { _, finish in
            finish(WebCaptureAnnotation(image: UIImage(cgImage: self.flatImage(width: 12, height: 6)), notes: []))
        }
        let expectation = expectation(description: "delivered")
        handler.handle(body: ["params": ["format": "png"]]) { response in
            XCTAssertEqual((response as? [String: Any])?["width"] as? Int, 12)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(legacyCalls, 0)
    }

    @MainActor
    func testACancelFromTheAnnotatedEditorStagesNothing() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        handler.annotatedEditor = { _, finish in finish(nil) }
        let expectation = expectation(description: "cancelled")
        handler.handle(body: ["params": ["format": "png"]]) { response in
            XCTAssertEqual((response as? [String: Any])?["status"] as? String, "cancelled")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(store.count, 0)
    }

    @MainActor
    func testEditFalseStillAnswersWithoutTheNotesFieldsFilled() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        handler.annotatedEditor = { _, finish in
            XCTFail("edit: false must not present the editor"); finish(nil)
        }
        let expectation = expectation(description: "delivered")
        handler.handle(body: ["params": ["edit": false, "format": "png"]]) { response in
            let payload = response as? [String: Any]
            XCTAssertEqual((payload?["notes"] as? [Any])?.count, 0)
            XCTAssertTrue(payload?["merged"] is NSNull)
            XCTAssertTrue(payload?["original"] is NSNull)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(store.count, 1)
    }
}
