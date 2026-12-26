import XCTest
@testable import WebBridgeKit

@MainActor
final class WebVideoPickTests: XCTestCase {
    private func makeHandler() -> WebVideoPickerHandler {
        let handler = WebVideoPickerHandler()
        handler.store = WebBlobStore(
            rootDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("wbk-video-tests-\(UUID().uuidString)", isDirectory: true)
        )
        handler.presenter = { _ in }
        return handler
    }

    private func handle(_ handler: WebVideoPickerHandler, _ params: [String: Any]) -> [String: Any] {
        var result: [String: Any]?
        let done = expectation(description: "handled")
        handler.handle(body: ["action": "pickVideo", "params": params]) { value in
            result = value as? [String: Any]
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        return result ?? [:]
    }

    func testRequestValidation() {
        XCTAssertEqual(
            WebVideoPickerHandler.parse([:]),
            .success(.init(options: .default))
        )
        XCTAssertEqual(
            WebVideoPickerHandler.parse(["source": "camera"]),
            .failure(.invalidParams(["source"]))
        )
        XCTAssertEqual(
            WebVideoPickerHandler.parse(["maxCount": 2]),
            .failure(.invalidParams(["maxCount"]))
        )
        XCTAssertEqual(
            WebVideoPickerHandler.parse(["preset": "1080p"]),
            .success(.init(options: WebVideoTranscodeOptions(
                preset: .p1080,
                maxFPS: nil,
                trimStart: nil,
                trimDuration: nil
            )))
        )
        XCTAssertEqual(
            WebVideoPickerHandler.parse(["preset": "gif"]),
            .failure(.invalidParams(["preset"]))
        )
        XCTAssertEqual(
            WebVideoPickerHandler.parse(["maxFPS": 0]),
            .failure(.invalidParams(["maxFPS"]))
        )
        XCTAssertEqual(
            WebVideoPickerHandler.parse(["trimStart": -1]),
            .failure(.invalidParams(["trimStart"]))
        )
        XCTAssertEqual(
            WebVideoPickerHandler.parse(["trimDuration": 0]),
            .failure(.invalidParams(["trimDuration"]))
        )
    }

    func testDocumentedAndNativePresetsMatch() throws {
        typealias Preset = WebVideoTranscodeOptions.Preset
        for preset in Preset.allCases {
            let request = try WebVideoPickerHandler.parse(["preset": preset.rawValue]).get()
            XCTAssertEqual(request.options.preset, preset)
        }
        for (input, expected) in [("1080p", Preset.p1080), ("720P", .p720), ("P1080", .p1080)] {
            let request = try WebVideoPickerHandler.parse(["preset": input]).get()
            XCTAssertEqual(request.options.preset, expected)
        }
        for invalid: Any in ["4k", "p480", "1080", 720] {
            XCTAssertEqual(WebVideoPickerHandler.parse(["preset": invalid]), .failure(.invalidParams(["preset"])))
        }
    }

    func testCancelOfUnknownTaskIsIdle() {
        let handler = makeHandler()
        let idle = handle(handler, ["action": "cancel", "taskId": "missing"])["data"] as? [String: Any]
        XCTAssertEqual(idle?["status"] as? String, "idle")
    }

    func testInvalidPresetIsRejectedBeforePresenting() {
        let handler = makeHandler()
        handler.presenter = { _ in XCTFail("Invalid parameters must not open the picker") }
        handler.isExportSupported = { _ in
            XCTFail("No source file was selected")
            return false
        }

        let payload = handle(handler, ["preset": "gif"])
        XCTAssertEqual(payload["code"] as? Int, 400)
        XCTAssertEqual(payload["error"] as? String, "INVALID_PARAMS")
        XCTAssertEqual(payload["fields"] as? [String], ["preset"])
    }

    func testUnsupportedExportIsRejectedForTheSelectedFile() {
        let handler = makeHandler()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("selected-\(UUID().uuidString).mov")
        handler.presenter = { _ in XCTFail("The picker must not reopen after selection") }
        handler.isExportSupported = { url in
            XCTAssertEqual(url, source)
            return false
        }

        let done = expectation(description: "unsupported export")
        done.assertForOverFulfill = true
        let task = VideoPickTask(id: UUID().uuidString, appID: "test.video", request: .init(options: .default)) { value in
            let payload = value as? [String: Any]
            XCTAssertEqual(payload?["success"] as? Bool, false)
            XCTAssertEqual(payload?["code"] as? Int, 422)
            XCTAssertEqual(payload?["error"] as? String, "ENCODE_UNSUPPORTED")
            XCTAssertEqual(payload?["format"] as? String, "mp4")
            done.fulfill()
        }
        withExtendedLifetime(handler) {
            handler.pickedFile(task, url: source)
            wait(for: [done], timeout: 2)
        }
        XCTAssertNil(task.takeCompletion())
    }

    func testCapabilityMappingFollowsTheRequestedSource() {
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(for: "pickVideo", body: [:]), .photoLibrary)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.affectedCapabilities(for: "pickVideo"), [.photoLibrary])
        XCTAssertTrue(HTMLAppBridgeCapabilityPolicy.mediaActions.contains("pickVideo"))
    }

    func testStageFileMovesWithoutLoadingIntoMemory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wbk-video-stage-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.mp4")
        let payload = Data(repeating: 0xAB, count: 2048)
        try payload.write(to: source)
        let store = WebBlobStore(rootDirectory: directory)
        let blob = try store.stageFile(
            at: source,
            appID: "app",
            taskID: "task",
            fileExtension: "mp4",
            mimeType: "video/mp4"
        )

        XCTAssertEqual(blob.size, 2048)
        XCTAssertEqual(blob.mimeType, "video/mp4")
        XCTAssertEqual(store.url(for: blob).scheme, "wbk-blob")
        XCTAssertEqual(try Data(contentsOf: blob.url), payload)
    }
}
