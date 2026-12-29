import XCTest
import UIKit
@testable import WebBridgeKit

/// Blob store: staging, lookup, expiry, quota and session cleanup.
final class WebBlobStoreTests: XCTestCase {
    private var directory: URL!
    private var now: Date!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wbk-blob-tests-\(UUID().uuidString)", isDirectory: true)
        now = Date()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore(quota: Int64 = .max, ttl: TimeInterval = 600) -> WebBlobStore {
        WebBlobStore(rootDirectory: directory, timeToLive: ttl, quotaBytes: quota, now: { [self] in now })
    }

    func testStagedBlobResolvesByTokenWithMimeAndURL() throws {
        let store = makeStore()
        let data = Data(repeating: 0xAB, count: 2048)
        let blob = try store.stage(appID: "app", taskID: "task", data: data, fileExtension: "jpg", mimeType: "image/jpeg")
        XCTAssertEqual(blob.size, 2048)
        XCTAssertEqual(blob.mimeType, "image/jpeg")
        XCTAssertEqual(blob.id.count, 32)
        XCTAssertEqual(store.url(for: blob).absoluteString, "wbk-blob://\(blob.id)/\(blob.id).jpg")

        let resolved = try store.file(for: blob.id)
        XCTAssertEqual(resolved.size, 2048)
        XCTAssertEqual(resolved.mimeType, "image/jpeg")
        XCTAssertEqual(try Data(contentsOf: resolved.url), data)
        XCTAssertTrue(resolved.url.path.hasPrefix(directory.path))
        XCTAssertTrue(resolved.url.pathComponents.contains(WebBlobStore.scopeDirectory(appID: "app")))
    }

    func testUnknownAndExpiredTokensAreRejected() throws {
        let store = makeStore(ttl: 60)
        XCTAssertThrowsError(try store.file(for: String(repeating: "0", count: 32))) { error in
            XCTAssertEqual(error as? WebBlobStoreError, .notFound)
        }
        let blob = try store.stage(appID: "app", taskID: "task", data: Data([1, 2, 3]), fileExtension: "png", mimeType: "image/png")
        now = now.addingTimeInterval(61)
        XCTAssertThrowsError(try store.file(for: blob.id)) { error in
            XCTAssertEqual(error as? WebBlobStoreError, .expired)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.url.path), "expired blob is deleted on lookup")
    }

    func testTaskAndSessionRemovalDropOnlyTheirOwnBlobs() throws {
        let store = makeStore()
        let a1 = try store.stage(appID: "app-a", taskID: "t1", data: Data([1]), fileExtension: "jpg", mimeType: "image/jpeg")
        let a2 = try store.stage(appID: "app-a", taskID: "t2", data: Data([2]), fileExtension: "jpg", mimeType: "image/jpeg")
        let b1 = try store.stage(appID: "app-b", taskID: "t1", data: Data([3]), fileExtension: "jpg", mimeType: "image/jpeg")
        store.removeTask(appID: "app-a", taskID: "t1")
        XCTAssertThrowsError(try store.file(for: a1.id))
        XCTAssertNoThrow(try store.file(for: a2.id))
        XCTAssertNoThrow(try store.file(for: b1.id))
        store.removeSession(appID: "app-a")
        XCTAssertThrowsError(try store.file(for: a2.id))
        XCTAssertNoThrow(try store.file(for: b1.id), "another app's session is untouched")
    }

    func testQuotaEvictsTheOldestBlobFirst() throws {
        let store = makeStore(quota: 2500)
        let first = try store.stage(appID: "app", taskID: "t", data: Data(repeating: 1, count: 1000), fileExtension: "jpg", mimeType: "image/jpeg")
        now = now.addingTimeInterval(1)
        _ = try store.stage(appID: "app", taskID: "t", data: Data(repeating: 2, count: 1000), fileExtension: "jpg", mimeType: "image/jpeg")
        now = now.addingTimeInterval(1)
        let third = try store.stage(appID: "app", taskID: "t", data: Data(repeating: 3, count: 1000), fileExtension: "jpg", mimeType: "image/jpeg")
        XCTAssertLessThanOrEqual(store.totalBytes, 2500)
        XCTAssertThrowsError(try store.file(for: first.id), "oldest blob evicted")
        XCTAssertNoThrow(try store.file(for: third.id), "newest blob kept")
    }

    func testIndexRebuildsFromDiskAndPurgesExpiredOnLaunch() throws {
        let store = makeStore(ttl: 60)
        let fresh = try store.stage(appID: "app", taskID: "t", data: Data([9]), fileExtension: "webp", mimeType: "image/webp")
        let relaunched = makeStore(ttl: 60)
        XCTAssertNoThrow(try relaunched.file(for: fresh.id), "a live blob is rediscovered from disk")
        now = now.addingTimeInterval(100)
        let afterExpiry = makeStore(ttl: 60)
        XCTAssertThrowsError(try afterExpiry.file(for: fresh.id), "an expired blob is purged on launch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.url.path))
    }
}

/// Scheme handler response construction (pure parts, no WKURLSchemeTask).
final class WebBlobURLSchemeHandlerTests: XCTestCase {
    private let token = String(repeating: "a1", count: 16)
    private let url = URL(string: "wbk-blob://\(String(repeating: "a1", count: 16))/\(String(repeating: "a1", count: 16)).jpg")!

    private func blob(size: Int64) -> WebBlobFile {
        WebBlobFile(
            id: token, fileName: "\(token).jpg", url: URL(fileURLWithPath: "/tmp/x.jpg"), size: size,
            mimeType: "image/jpeg", createdAt: Date(), expiresAt: Date().addingTimeInterval(60)
        )
    }

    func testTokenParsingAcceptsOnlyWellFormedBlobs() {
        XCTAssertEqual(WebBlobResponseBuilder.token(from: url), token)
        XCTAssertNil(WebBlobResponseBuilder.token(from: URL(string: "wbk-blob://short/x.jpg")!))
        XCTAssertNil(WebBlobResponseBuilder.token(from: URL(string: "wbk-blob://\(token)zz/x.jpg")!))
        XCTAssertNil(WebBlobResponseBuilder.token(from: URL(string: "https://example.com/\(token)/x.jpg")!))
    }

    func testNavigationRequestsAreRefused() {
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        XCTAssertTrue(WebBlobResponseBuilder.isNavigation(request))
        request.setValue("image/avif,image/webp,*/*", forHTTPHeaderField: "Accept")
        XCTAssertFalse(WebBlobResponseBuilder.isNavigation(request))
        XCTAssertFalse(WebBlobResponseBuilder.isNavigation(URLRequest(url: url)))
    }

    func testFullResponseCarriesStreamingHeaders() throws {
        let response = try XCTUnwrap(WebBlobResponseBuilder.response(url: url, blob: blob(size: 3000), range: nil))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Length"), "3000")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "*")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertNil(response.value(forHTTPHeaderField: "Content-Range"))
    }

    func testRangeRequestsProduce206WithContentRange() throws {
        var request = URLRequest(url: url)
        request.setValue("bytes=1000-1999", forHTTPHeaderField: "Range")
        let range = WebBlobRange(request: request, fileSize: 3000)
        XCTAssertEqual(range?.lower, 1000)
        XCTAssertEqual(range?.upper, 1999)
        let response = try XCTUnwrap(WebBlobResponseBuilder.response(url: url, blob: blob(size: 3000), range: range))
        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "bytes 1000-1999/3000")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Length"), "1000")

        request.setValue("bytes=500-", forHTTPHeaderField: "Range")
        let openEnded = WebBlobRange(request: request, fileSize: 3000)
        XCTAssertEqual(openEnded?.lower, 500)
        XCTAssertEqual(openEnded?.upper, 2999)
        request.setValue("bytes=-500", forHTTPHeaderField: "Range")
        let suffix = WebBlobRange(request: request, fileSize: 3000)
        XCTAssertEqual(suffix?.lower, 2500)
        XCTAssertEqual(suffix?.upper, 2999)
        request.setValue("bytes=9999-", forHTTPHeaderField: "Range")
        XCTAssertNil(WebBlobRange(request: request, fileSize: 3000), "out-of-range start is ignored")
    }
}

/// Image transcoding and option validation.
final class WebImageTranscoderTests: XCTestCase {
    private func pngImage(width: Int, height: Int) throws -> URL {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            UIColor.white.setFill()
            context.fill(CGRect(x: 10, y: 10, width: width / 4, height: height / 4))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try image.pngData()!.write(to: url)
        return url
    }

    func testLosslessFormatsAreAlwaysEncodableAndProbedAtRuntime() {
        let formats = WebImageTranscoder.supportedFormats()
        XCTAssertTrue(formats.contains("jpeg"))
        XCTAssertTrue(formats.contains("png"))
        XCTAssertEqual(Set(formats).subtracting(["jpeg", "png", "heic", "webp"]), [], "only advertised formats")
        XCTAssertTrue(WebImageFormat.allCases.filter { WebImageTranscoder.isEncodingSupported($0) }.map(\.rawValue) == formats)
    }

    func testDownsamplingBoundsTheLongestSideAndShrinksThePayload() throws {
        let source = try pngImage(width: 1200, height: 900)
        defer { try? FileManager.default.removeItem(at: source) }
        let options = WebImageTranscodeOptions(quality: 0.8, maxDimension: 300, format: .jpeg, stripLocation: true, keepExif: false)
        let output = try WebImageTranscoder.transcode(fileURL: source, options: options)
        XCTAssertEqual(output.width, 300)
        XCTAssertEqual(output.height, 225)
        XCTAssertEqual(output.format, .jpeg)
        XCTAssertNotNil(UIImage(data: output.data), "output decodes back into an image")
        XCTAssertGreaterThan(output.bytesOriginal, 0)
        XCTAssertEqual(WebBlobStore.mimeType(forExtension: output.format.fileExtension), "image/jpeg")
    }

    func testOriginalResolutionIsKeptWhenMaxDimensionIsZero() throws {
        let source = try pngImage(width: 640, height: 480)
        defer { try? FileManager.default.removeItem(at: source) }
        let options = WebImageTranscodeOptions(quality: 1, maxDimension: 0, format: .png, stripLocation: true, keepExif: false)
        let output = try WebImageTranscoder.transcode(fileURL: source, options: options)
        XCTAssertEqual(output.width, 640)
        XCTAssertEqual(output.height, 480)
    }

    func testOptionValidationRejectsOutOfRangeValues() {
        XCTAssertEqual(WebImageTranscodeOptions.parse([:]), .success(.default))
        let badQuality = WebImageTranscodeOptions.parse(["quality": 1.5])
        XCTAssertEqual(badQuality, .failure(.invalidParams(["quality"])))
        let badDimension = WebImageTranscodeOptions.parse(["maxDimension": 100])
        XCTAssertEqual(badDimension, .failure(.invalidParams(["maxDimension"])))
        let badFormat = WebImageTranscodeOptions.parse(["format": "gif"])
        XCTAssertEqual(badFormat, .failure(.invalidParams(["format"])))
        let ok = WebImageTranscodeOptions.parse(["quality": 0.5, "maxDimension": 1280, "format": "webp", "stripLocation": false, "keepExif": true])
        XCTAssertEqual(ok, .success(WebImageTranscodeOptions(quality: 0.5, maxDimension: 1280, format: .webp, stripLocation: false, keepExif: true)))
    }
}

/// `pickImage` handler: parameter validation, cancellation and capability mapping.
@MainActor
final class WebMediaPickerHandlerTests: XCTestCase {
    private func makeHandler() -> WebMediaPickerHandler {
        let handler = WebMediaPickerHandler()
        handler.store = WebBlobStore(
            rootDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("wbk-pick-tests-\(UUID().uuidString)", isDirectory: true)
        )
        handler.presenter = { _ in }
        return handler
    }

    private func handle(_ handler: WebMediaPickerHandler, _ params: [String: Any]) -> [String: Any] {
        var result: [String: Any]?
        let done = expectation(description: "handled")
        handler.handle(body: ["action": "pickImage", "params": params]) { value in
            result = value as? [String: Any]
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        return result ?? [:]
    }

    func testRequestValidation() {
        XCTAssertEqual(WebMediaPickerHandler.parse([:]), .success(.init(source: .library, maxCount: 1, options: .default)))
        XCTAssertEqual(WebMediaPickerHandler.parse(["source": "camera", "maxCount": 5]).map(\.maxCount), .success(1))
        XCTAssertEqual(WebMediaPickerHandler.parse(["source": "gallery"]), .failure(.invalidParams(["source"])))
        XCTAssertEqual(WebMediaPickerHandler.parse(["maxCount": 10]), .failure(.tooMany(9)))
        XCTAssertEqual(WebMediaPickerHandler.parse(["maxCount": 0]), .failure(.invalidParams(["maxCount"])))
        XCTAssertEqual(WebMediaPickerHandler.parse(["quality": 2]), .failure(.invalidParams(["quality"])))
    }

    func testRejectsTooManyUnsupportedEncodingAndMissingCameraWithoutPresenting() {
        let handler = makeHandler()
        var presented = 0
        handler.presenter = { _ in presented += 1 }
        handler.supportsEncoding = { _ in false }
        handler.isCameraAvailable = { false }

        let tooMany = handle(handler, ["maxCount": 12])
        XCTAssertEqual(tooMany["code"] as? Int, 429)
        XCTAssertEqual(tooMany["error"] as? String, "TOO_MANY")
        let unsupported = handle(handler, ["format": "webp"])
        XCTAssertEqual(unsupported["code"] as? Int, 422)
        XCTAssertEqual(unsupported["error"] as? String, "ENCODE_UNSUPPORTED")
        let noCamera = handle(handler, ["source": "camera"])
        XCTAssertEqual(noCamera["code"] as? Int, 404)
        XCTAssertEqual(noCamera["error"] as? String, "SOURCE_UNAVAILABLE")
        XCTAssertEqual(presented, 0, "nothing is presented for rejected requests")
    }

    func testCancelOfUnknownTaskIsIdleAndRevokeCancelsPendingPick() {
        let handler = makeHandler()
        let idle = handle(handler, ["action": "cancel", "taskId": "missing"])["data"] as? [String: Any]
        XCTAssertEqual(idle?["status"] as? String, "idle")

        var first: [String: Any]?
        let started = expectation(description: "pick started")
        handler.handle(body: ["action": "pickImage", "params": ["source": "library"]]) { value in
            first = value as? [String: Any]
            started.fulfill()
        }
        XCTAssertNil(first, "the pick stays pending until the user acts")
        handler.htmlAppCapabilityDidRevoke()
        wait(for: [started], timeout: 2)
        XCTAssertEqual(first?["code"] as? Int, 499, "the pending pick resolves with the cancel payload")
        XCTAssertEqual(first?["error"] as? String, "CANCELLED")
        XCTAssertEqual(handler.store.count, 0, "no blob survives a revoked session")
    }

    func testCapabilityMappingFollowsTheRequestedSource() {
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(for: "pickImage", body: [:]), .photoLibrary)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(for: "pickImage", body: ["params": ["source": "camera"]]), .camera)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.affectedCapabilities(for: "pickImage"), [.photoLibrary, .camera])
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.affectedCapabilities(for: "photo"), [.photoLibrary])
        XCTAssertTrue(HTMLAppBridgeCapabilityPolicy.mediaActions.contains("pickImage"))
        XCTAssertEqual(WebMediaPickError.encodeUnsupported("webp").code, 422)
        XCTAssertEqual(WebMediaPickError.tooMany(9).name, "TOO_MANY")
    }
}
