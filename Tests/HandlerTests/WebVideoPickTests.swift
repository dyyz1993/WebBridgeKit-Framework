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

    func testRejectsUnsupportedExportWithoutPresenting() {
        let handler = makeHandler()
        var presented = 0
        handler.presenter = { _ in presented += 1 }
        handler.isExportSupported = { _ in false }
        let payload = handle(handler, [:])
        XCTAssertEqual(payload["code"] as? Int, 422)
        XCTAssertEqual(payload["error"] as? String, "ENCODE_UNSUPPORTED")
        XCTAssertEqual(presented, 0)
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
