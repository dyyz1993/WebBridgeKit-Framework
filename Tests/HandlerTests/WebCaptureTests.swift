import XCTest
import UIKit
import WebKit
@testable import WebBridgeKit

final class WebCaptureParameterTests: XCTestCase {
    private func parse(_ params: [String: Any]) throws -> WebCaptureHandler.Request {
        switch WebCaptureHandler.parse(params) {
        case .success(let request): return request
        case .failure(let error): XCTFail("unexpected \(error)"); throw error
        }
    }

    private func invalidFields(_ params: [String: Any]) -> [String] {
        if case .failure(.invalidParams(let fields)) = WebCaptureHandler.parse(params) { return fields }
        return []
    }

    func testDefaultsAreEditWebPLosslessOriginalSize() throws {
        let request = try parse([:])
        XCTAssertTrue(request.edit)
        XCTAssertEqual(request.format, .webp)
        XCTAssertEqual(request.quality, 1.0)
        XCTAssertEqual(request.maxDimension, 0)
        XCTAssertTrue(request.lossless)
    }

    func testFormatAcceptsJpegAliasAndIsCaseInsensitive() throws {
        XCTAssertEqual(try parse(["format": "JPG"]).format, .jpeg)
        XCTAssertEqual(try parse(["format": "Png"]).format, .png)
    }

    func testPngIsAlwaysLosslessEvenWithoutQuality() throws {
        let request = try parse(["format": "png"])
        XCTAssertTrue(request.lossless)
    }

    func testLossyWebPAndJpegReportLosslessFalse() throws {
        XCTAssertFalse(try parse(["quality": 0.85]).lossless)
        XCTAssertFalse(try parse(["format": "jpeg", "quality": 0.9]).lossless)
    }

    func testNumbersMayArriveAsIntOrDouble() throws {
        XCTAssertEqual(try parse(["quality": 1]).quality, 1.0)
        XCTAssertEqual(try parse(["maxDimension": 1920]).maxDimension, 1920)
    }

    func testInvalidParametersAreNamed() {
        XCTAssertEqual(Set(invalidFields(["format": "heic"])), ["format"])
        XCTAssertEqual(Set(invalidFields(["quality": 1.5])), ["quality"])
        XCTAssertEqual(Set(invalidFields(["maxDimension": 100])), ["maxDimension"])
        XCTAssertEqual(Set(invalidFields(["edit": "yes"])), ["edit"])
        XCTAssertEqual(Set(invalidFields(["format": "png", "quality": 0.8])), ["quality"])
    }

    func testSnapshotPixelSizeUsesScreenScaleAndCapsTheLongestSide() {
        let view = CGSize(width: 393, height: 852)
        let native = WebCaptureHandler.snapshotPixelSize(viewSize: view, scale: 3, maxDimension: 0)
        XCTAssertEqual(native, CGSize(width: 1179, height: 2556))

        let capped = WebCaptureHandler.snapshotPixelSize(viewSize: view, scale: 3, maxDimension: 1920)
        XCTAssertEqual(capped.height, 1920)
        XCTAssertEqual(capped.width, 885, "aspect ratio is kept")

        let landscape = CGSize(width: 852, height: 393)
        let cappedLandscape = WebCaptureHandler.snapshotPixelSize(viewSize: landscape, scale: 2, maxDimension: 1280)
        XCTAssertEqual(cappedLandscape.width, 1280)
        XCTAssertEqual(cappedLandscape.height, 590)
    }

    func testSnapshotPixelSizeRefusesEmptyViews() {
        XCTAssertEqual(WebCaptureHandler.snapshotPixelSize(viewSize: .zero, scale: 3, maxDimension: 0), .zero)
    }

    func testCapabilityPolicyMapsCaptureToFileExportWithoutSystemPermission() {
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(for: "captureScreenshot", body: [:]), .fileExport)
        XCTAssertTrue(HTMLAppBridgeCapabilityPolicy.mediaActions.contains("captureScreenshot"))
        XCTAssertNil(HTMLAppBridgeCapabilityPolicy.controlledAction(for: "captureScreenshot"),
                     "not a V2 declaration-only action: it always needs the grant")
    }

    @MainActor
    func testAvailableFormatsListWebPOnlyWhenTheEncoderIsLinked() {
        let formats = WebCaptureHandler.availableFormats()
        XCTAssertTrue(formats.contains("jpeg"))
        XCTAssertTrue(formats.contains("png"))
        XCTAssertEqual(formats.contains("webp"), WebPEncoding.isAvailable)
        XCTAssertFalse(formats.contains("heic"))
    }
}

final class WebCaptureDeliveryTests: XCTestCase {
    private var directory: URL!
    private var store: WebBlobStore!
    private var retainedView: WKWebView?

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wbk-capture-tests-\(UUID().uuidString)", isDirectory: true)
        store = WebBlobStore(rootDirectory: directory, timeToLive: 600, quotaBytes: .max, now: Date.init)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A flat 8×8 image: every pixel is the same colour, so lossless WebP must
    /// reproduce it exactly and come out far smaller than the raw bytes.
    private func flatImage(width: Int = 8, height: Int = 8, color: (UInt8, UInt8, UInt8, UInt8) = (240, 60, 120, 255)) -> CGImage {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            pixels[index * 4] = color.0; pixels[index * 4 + 1] = color.1
            pixels[index * 4 + 2] = color.2; pixels[index * 4 + 3] = color.3
        }
        let data = Data(pixels) as CFData
        let provider = CGDataProvider(data: data)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    /// The handler snapshots `webView`; tests substitute the snapshot itself
    /// but the handler still requires a sized view to exist.
    @MainActor
    private func makeHandler() -> WebCaptureHandler {
        let handler = WebCaptureHandler()
        handler.store = store
        // `webView` is weak, so the fixture keeps the view alive for the test.
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        handler.webView = view
        retainedView = view
        return handler
    }

    private func decodedPixels(_ data: Data) throws -> (width: Int, height: Int, pixels: [UInt8]) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw WebMediaPickError.decodeFailed
        }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (image.width, image.height, pixels)
    }

    func testLosslessWebPRoundTripsPixelExact() throws {
        try XCTSkipUnless(WebPEncoding.isAvailable, "libwebp not linked in this build")
        let image = flatImage()
        let data = try WebPEncoding.encode(image, options: .lossless)
        XCTAssertEqual(Array(data.prefix(4)), [0x52, 0x49, 0x46, 0x46], "RIFF header")
        XCTAssertEqual(String(data: data.subdata(in: 8..<12), encoding: .ascii), "WEBP")
        XCTAssertLessThan(data.count, 8 * 8 * 4, "smaller than the raw pixels")

        let decoded = try decodedPixels(data)
        XCTAssertEqual(decoded.width, 8)
        XCTAssertEqual(decoded.height, 8)
        for index in 0..<(8 * 8) {
            let base = index * 4
            XCTAssertEqual(Array(decoded.pixels[base..<(base + 4)]), [240, 60, 120, 255], "pixel \(index)")
        }
    }

    func testLossyWebPIsSmallerThanLosslessOnANoisyImage() throws {
        try XCTSkipUnless(WebPEncoding.isAvailable, "libwebp not linked in this build")
        // Gradient + per-pixel noise: lossy compression has something to save.
        let width = 96, height = 96
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var seed: UInt32 = 12345
        for y in 0..<height {
            for x in 0..<width {
                seed = seed &* 1664525 &+ 1013904223
                let noise = UInt8(truncatingIfNeeded: seed >> 24)
                let index = (y * width + x) * 4
                pixels[index] = UInt8(x % 256); pixels[index + 1] = UInt8(y % 256)
                pixels[index + 2] = noise; pixels[index + 3] = 255
            }
        }
        let image = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        )!
        let lossless = try WebPEncoding.encode(image, options: .lossless)
        let lossy = try WebPEncoding.encode(image, options: .init(quality: 0.8))
        XCTAssertLessThan(lossy.count, lossless.count, "lossy \(lossy.count) vs lossless \(lossless.count)")
    }

    func testEncoderRejectsEffortOutsideTheSupportedRange() throws {
        try XCTSkipUnless(WebPEncoding.isAvailable, "libwebp not linked in this build")
        XCTAssertThrowsError(try WebPEncoding.encode(flatImage(), options: .init(quality: 1.0, effort: 7))) { error in
            XCTAssertEqual(error as? WebPEncoding.Failure, .encodeFailed)
        }
    }

    @MainActor
    func testStaticEditorAppliesToHandlersWithoutAnInstanceOverride() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        let previous = WebCaptureHandler.annotationEditor
        defer { WebCaptureHandler.annotationEditor = previous }
        var calls = 0
        WebCaptureHandler.annotationEditor = { _, finish in calls += 1; finish(nil) }

        let expectation = expectation(description: "cancelled through the static editor")
        handler.handle(body: ["params": ["edit": true]]) { response in
            XCTAssertEqual((response as? [String: Any])?["status"] as? String, "cancelled")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(calls, 1, "the host-level editor must serve handlers that set no override")
        XCTAssertEqual(store.count, 0)
    }

    @MainActor
    func testCancelReturnsStatusWithoutStagingABlob() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        handler.annotationEditor = { _, finish in finish(nil) }

        let expectation = expectation(description: "cancelled")
        handler.handle(body: ["params": ["edit": true]]) { response in
            XCTAssertEqual((response as? [String: Any])?["status"] as? String, "cancelled")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(store.count, 0)
    }

    @MainActor
    func testEditFalseSkipsTheEditorAndStagesABlob() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage()))) }
        var editorCalls = 0
        handler.annotationEditor = { _, finish in editorCalls += 1; finish(nil) }

        let expectation = expectation(description: "delivered")
        handler.handle(body: ["params": ["edit": false, "format": "png"]]) { response in
            let payload = response as? [String: Any]
            XCTAssertEqual(payload?["status"] as? String, nil)
            XCTAssertEqual(payload?["format"] as? String, "png")
            XCTAssertEqual(payload?["lossless"] as? Bool, true)
            XCTAssertEqual(payload?["mime"] as? String, "image/png")
            XCTAssertEqual(payload?["width"] as? Int, 8)
            XCTAssertEqual(payload?["height"] as? Int, 8)
            let url = payload?["url"] as? String ?? ""
            XCTAssertTrue(url.hasPrefix("wbk-blob://"), url)
            XCTAssertNil(payload?["data"], "the image is never inlined as base64")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(editorCalls, 0, "edit: false must not present the editor")
        // `stage` runs on the handler's work queue and the completion is
        // dispatched to main from inside that block, so by the time the
        // expectation fires the blob is registered.
        XCTAssertEqual(store.count, 1)
    }

    @MainActor
    func testEditedImageIsWhatGetsEncoded() {
        let handler = makeHandler()
        handler.snapshot = { _, _, done in done(.success(UIImage(cgImage: self.flatImage(width: 4, height: 4)))) }
        handler.annotationEditor = { _, finish in finish(UIImage(cgImage: self.flatImage(width: 12, height: 6))) }

        let expectation = expectation(description: "edited")
        handler.handle(body: ["params": ["format": "png"]]) { response in
            let payload = response as? [String: Any]
            XCTAssertEqual(payload?["width"] as? Int, 12)
            XCTAssertEqual(payload?["height"] as? Int, 6)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
    }

    @MainActor
    func testInvalidParametersAreRejectedBeforeAnySnapshot() {
        let handler = WebCaptureHandler()
        var snapshotCalls = 0
        handler.snapshot = { _, _, done in snapshotCalls += 1; done(.success(UIImage())) }
        let expectation = expectation(description: "rejected")
        handler.handle(body: ["params": ["format": "heic"]]) { response in
            let payload = response as? [String: Any]
            XCTAssertEqual(payload?["error"] as? String, "INVALID_PARAMS")
            XCTAssertEqual(Set((payload?["fields"] as? [String]) ?? []), ["format"])
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(snapshotCalls, 0)
    }
}
