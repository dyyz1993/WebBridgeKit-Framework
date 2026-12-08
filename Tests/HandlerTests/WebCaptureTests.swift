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
        XCTAssertEqual(request.notes, .both)
    }

    func testNotesAcceptsTheFourValuesCaseInsensitively() throws {
        XCTAssertEqual(try parse(["notes": "both"]).notes, .both)
        XCTAssertEqual(try parse(["notes": "IMAGE"]).notes, .image)
        XCTAssertEqual(try parse(["notes": "Separate"]).notes, .separate)
        XCTAssertEqual(try parse(["notes": "none"]).notes, .none)
    }

    func testAnUnknownNotesValueIsNamedWithTheOtherProblems() {
        XCTAssertEqual(Set(invalidFields(["notes": "maybe"])), ["notes"])
        XCTAssertEqual(Set(invalidFields(["notes": 1])), ["notes"])
        XCTAssertEqual(Set(invalidFields(["notes": "yes", "format": "heic"])), ["notes", "format"])
    }

    func testNotesModesAreAdvertisedInStableOrder() {
        XCTAssertEqual(WebCaptureNotesMode.allCases.map(\.rawValue), ["both", "image", "separate", "none"])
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

    // MARK: - Snapshot size
    //
    // `WKSnapshotConfiguration.snapshotWidth` is in points and WebKit renders
    // them at the backing scale. Handing it points already multiplied by the
    // scale came back scaled twice: a 393×600pt panel produced 3537×5400.

    /// The picture WebKit returns for a request in points.
    private func pixels(_ points: CGSize, _ scale: CGFloat) -> CGSize {
        CGSize(width: (points.width * scale).rounded(), height: (points.height * scale).rounded())
    }

    func testSnapshotPointSizeIsTheViewsOwnPointsSoWebKitAppliesTheScaleOnce() {
        // The 80% panel and the lab card, both measured on a 3× simulator.
        let panel = CGSize(width: 393, height: 600)
        let panelPoints = WebCaptureHandler.snapshotPointSize(viewSize: panel, scale: 3, maxDimension: 0)
        XCTAssertEqual(panelPoints, panel)
        XCTAssertEqual(pixels(panelPoints, 3), CGSize(width: 1179, height: 1800), "not 3537×5400")

        let card = CGSize(width: 329, height: 200)
        let cardPoints = WebCaptureHandler.snapshotPointSize(viewSize: card, scale: 3, maxDimension: 0)
        XCTAssertEqual(cardPoints, card)
        XCTAssertEqual(pixels(cardPoints, 3), CGSize(width: 987, height: 600), "not 2961×1800")

        // The full screen, which is what the docs' example numbers describe.
        XCTAssertEqual(pixels(WebCaptureHandler.snapshotPointSize(viewSize: CGSize(width: 393, height: 852), scale: 3, maxDimension: 0), 3),
                       CGSize(width: 1179, height: 2556))
    }

    func testSnapshotPointSizeLeavesAViewSmallerThanTheCapAlone() {
        // 393×852pt at 3× is 1179×2556: already inside 2560, so 2560 changes nothing.
        let view = CGSize(width: 393, height: 852)
        XCTAssertEqual(WebCaptureHandler.snapshotPointSize(viewSize: view, scale: 3, maxDimension: 2560), view)
    }

    func testSnapshotPointSizeShrinksToTheCapInWholePixels() {
        let view = CGSize(width: 393, height: 852)
        let capped = WebCaptureHandler.snapshotPointSize(viewSize: view, scale: 3, maxDimension: 1920)
        XCTAssertEqual(pixels(capped, 3), CGSize(width: 885, height: 1920), "aspect ratio is kept")
        XCTAssertEqual(capped, CGSize(width: 295, height: 640), "whole pixels, expressed in points")

        let landscape = CGSize(width: 852, height: 393)
        let cappedLandscape = WebCaptureHandler.snapshotPointSize(viewSize: landscape, scale: 2, maxDimension: 1280)
        XCTAssertEqual(pixels(cappedLandscape, 2), CGSize(width: 1280, height: 590))
    }

    func testSnapshotPointSizeNeverLetsTheLongestSideExceedTheCap() {
        let views = [
            CGSize(width: 393, height: 600), CGSize(width: 329, height: 200),
            CGSize(width: 1024, height: 768), CGSize(width: 768, height: 1024),
            CGSize(width: 414, height: 896)
        ]
        for scale in [2.0, 3.0] {
            for cap in [1280, 1920, 2560] {
                for view in views {
                    let points = WebCaptureHandler.snapshotPointSize(viewSize: view, scale: scale, maxDimension: cap)
                    let picture = pixels(points, scale)
                    let context = "\(view) at \(scale)× capped at \(cap) → \(points)pt = \(picture)px"
                    XCTAssertLessThanOrEqual(max(picture.width, picture.height), CGFloat(cap), context)
                    if max(view.width, view.height) * scale <= CGFloat(cap) {
                        XCTAssertEqual(points, view, "already inside the cap: \(context)")
                    } else {
                        XCTAssertEqual(max(picture.width, picture.height), CGFloat(cap), "the cap is used in full: \(context)")
                        let short = min(picture.width, picture.height)
                        let exact = min(view.width, view.height) * scale * CGFloat(cap) / (max(view.width, view.height) * scale)
                        XCTAssertEqual(short, exact, accuracy: 1, "aspect ratio kept to a pixel: \(context)")
                    }
                }
            }
        }
    }

    func testSnapshotPointSizeRefusesEmptyViews() {
        XCTAssertEqual(WebCaptureHandler.snapshotPointSize(viewSize: .zero, scale: 3, maxDimension: 0), .zero)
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
    var store: WebBlobStore!
    var retainedView: WKWebView?

    private final class SnapshotDocument: NSObject, WKNavigationDelegate {
        let finished = XCTestExpectation(description: "document loaded")

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finished.fulfill()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            XCTFail("document failed to load: \(error.localizedDescription)")
            finished.fulfill()
        }

        func webView(_ webView: WKWebView, didFailProvisional navigation: WKNavigation!, withError error: Error) {
            XCTFail("document failed to load: \(error.localizedDescription)")
            finished.fulfill()
        }
    }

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
    func flatImage(width: Int = 8, height: Int = 8, color: (UInt8, UInt8, UInt8, UInt8) = (240, 60, 120, 255)) -> CGImage {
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
    func makeHandler(frame: CGRect = CGRect(x: 0, y: 0, width: 393, height: 852)) -> WebCaptureHandler {
        let handler = WebCaptureHandler()
        handler.store = store
        // `webView` is weak, so the fixture keeps the view alive for the test.
        let view = WKWebView(frame: frame)
        handler.webView = view
        retainedView = view
        return handler
    }

    /// Calls the handler with `params`, and records the size it asked the
    /// snapshot for.
    @MainActor
    private func capture(_ handler: WebCaptureHandler, _ params: [String: Any]) -> (requested: CGSize?, payload: [String: Any]) {
        var requested: CGSize?
        handler.snapshot = { _, size, done in
            requested = size
            done(.success(UIImage(cgImage: self.flatImage())))
        }
        let answered = expectation(description: "capture answered")
        var payload: [String: Any] = [:]
        handler.handle(body: ["params": params]) { response in
            payload = (response as? [String: Any]) ?? [:]
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        return (requested, payload)
    }

    /// The lab card is a 329×200pt view that does not fill the screen. The
    /// snapshot is asked for those points; at 3× WebKit returns 987×600
    /// pixels, not 2961×1800.
    @MainActor
    func testTheSnapshotIsAskedForPointsOnAViewThatIsNotFullScreen() {
        let handler = makeHandler(frame: CGRect(x: 0, y: 0, width: 329, height: 200))
        handler.scale = { 3 }

        let result = capture(handler, ["edit": false, "format": "png"])

        XCTAssertEqual(result.requested, CGSize(width: 329, height: 200))
        XCTAssertEqual(result.payload["width"] as? Int, 8, "the receipt reports the picture's own pixels")
        XCTAssertEqual(result.payload["height"] as? Int, 8)
    }

    /// `maxDimension` is a pixel cap on a 393×852pt view: 1920 pixels is
    /// 640pt at 3×, asked for before the snapshot rather than resized after.
    @MainActor
    func testTheCapIsConvertedToPointsBeforeTheSnapshot() {
        let handler = makeHandler()
        handler.scale = { 3 }

        let result = capture(handler, ["edit": false, "format": "png", "maxDimension": 1920])

        XCTAssertEqual(result.requested, CGSize(width: 295, height: 640))
        XCTAssertEqual((result.requested?.width ?? 0) * 3, 885, accuracy: 0.001)
        XCTAssertEqual((result.requested?.height ?? 0) * 3, 1920, accuracy: 0.001)

        // A cap the native size already fits changes nothing.
        let roomy = makeHandler()
        roomy.scale = { 3 }
        XCTAssertEqual(capture(roomy, ["edit": false, "format": "png", "maxDimension": 2560]).requested,
                       CGSize(width: 393, height: 852))
    }

    /// The premise of the fix, read off WebKit itself rather than assumed:
    /// `snapshotWidth` is in points and the image comes back at the view's
    /// backing scale — 120pt is 360 pixels on a 3× screen, not 1080.
    @MainActor
    func testWebKitRendersTheRequestedPointsAtTheBackingScale() throws {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 120, height: 60))
        let document = SnapshotDocument()
        view.navigationDelegate = document
        view.loadHTMLString("<!doctype html><body style='margin:0;background:#f60'>lab</body>", baseURL: nil)
        wait(for: [document.finished], timeout: 15)
        let backingScale = view.traitCollection.displayScale
        try XCTSkipUnless(backingScale > 1, "needs a Retina simulator to tell points from pixels; the view reports \(backingScale)")

        let taken = expectation(description: "snapshot taken")
        var snapshot: Result<UIImage, Error>?
        WebCaptureHandler.takeSnapshot(view, CGSize(width: 120, height: 60)) { result in
            snapshot = result
            taken.fulfill()
        }
        wait(for: [taken], timeout: 20)
        let image: UIImage
        switch snapshot {
        case .success(let takenImage): image = takenImage
        case .failure(let error): throw XCTSkip("WebKit took no snapshot in this test host: \(error)")
        case nil: XCTFail("WebKit never answered"); return
        }

        let width = try XCTUnwrap(image.cgImage?.width)
        let height = try XCTUnwrap(image.cgImage?.height)
        XCTAssertEqual(width, 120 * Int(backingScale))
        XCTAssertEqual(height, 60 * Int(backingScale))
        XCTAssertNotEqual(width, 120 * Int(backingScale) * Int(backingScale))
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

    // MARK: - Scope

    private func invalidScopeFields(_ params: [String: Any]) -> [String] {
        if case .failure(.invalidParams(let fields)) = WebCaptureHandler.parse(params) { return fields }
        return []
    }

    func testScopeDefaultsToThePageAndAcceptsBothValues() throws {
        switch WebCaptureHandler.parse([:]) {
        case .success(let request): XCTAssertEqual(request.scope, .page)
        default: XCTFail("unexpected failure")
        }
        switch WebCaptureHandler.parse(["scope": "screen"]) {
        case .success(let request): XCTAssertEqual(request.scope, .screen)
        default: XCTFail("unexpected failure")
        }
        switch WebCaptureHandler.parse(["scope": "SCREEN"]) {
        case .success(let request): XCTAssertEqual(request.scope, .screen)
        default: XCTFail("unexpected failure")
        }
        XCTAssertEqual(Set(invalidScopeFields(["scope": "galaxy"])), ["scope"])
    }

    /// `scope: "screen"` must not touch the calling web view at all: the
    /// rendered app screen is the whole picture.
    @MainActor
    func testScreenScopeUsesTheDeviceFrameAndSkipsTheSnapshot() {
        let handler = makeHandler()
        var snapshotCalls = 0
        handler.snapshot = { _, _, done in snapshotCalls += 1; done(.success(UIImage(cgImage: self.flatImage()))) }
        handler.screenCapture = { done in done(.success(UIImage(cgImage: self.flatImage(width: 12, height: 6)))) }
        handler.annotationEditor = { _, finish in finish(nil) }

        let expectation = expectation(description: "delivered")
        handler.handle(body: ["params": ["scope": "screen", "edit": false, "format": "png"]]) { response in
            let payload = response as? [String: Any]
            XCTAssertEqual(payload?["width"] as? Int, 12)
            XCTAssertEqual(payload?["height"] as? Int, 6)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(snapshotCalls, 0, "a screen capture never snapshots the calling web view")
        XCTAssertEqual(store.count, 1)
    }

    private struct Declined: Error {}

    /// When the screen render fails, the page gets the source-unavailable
    /// error instead of a wrong picture.
    @MainActor
    func testScreenScopeReportsSourceUnavailableWhenEverythingFails() {
        let handler = makeHandler()
        handler.screenCapture = { done in done(.failure(Declined())) }

        let expectation = expectation(description: "unavailable")
        handler.handle(body: ["params": ["scope": "screen", "edit": false]]) { response in
            XCTAssertEqual((response as? [String: Any])?["error"] as? String, "SOURCE_UNAVAILABLE")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(store.count, 0)
    }

}
