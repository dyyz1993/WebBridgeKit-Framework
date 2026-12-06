import XCTest
@testable import WebBridgeKit

final class WebHapticHandlerTests: XCTestCase {

    // MARK: - All Valid Styles

    func testHapticHandler_LightStyle() {
        assertHapticStyleReturns("light")
    }

    func testHapticHandler_MediumStyle() {
        assertHapticStyleReturns("medium")
    }

    func testHapticHandler_HeavyStyle() {
        assertHapticStyleReturns("heavy")
    }

    func testHapticHandler_SuccessStyle() {
        assertHapticStyleReturns("success")
    }

    func testHapticHandler_WarningStyle() {
        assertHapticStyleReturns("warning")
    }

    func testHapticHandler_ErrorStyle() {
        assertHapticStyleReturns("error")
    }

    func testHapticHandler_SelectionStyle() {
        assertHapticStyleReturns("selection")
    }

    // MARK: - Default Style

    func testHapticHandler_MissingStyle_DefaultsToMedium() {
        let handler = WebHapticHandler()
        let expectation = XCTestExpectation(description: "haptic missing style")

        handler.handle(body: [:]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["style"] as? String, "medium")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - Invalid Style

    func testHapticHandler_InvalidStyle_StillReturnsStyle() {
        let handler = WebHapticHandler()
        let expectation = XCTestExpectation(description: "haptic invalid style")

        handler.handle(body: ["style": "nonexistent"]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["style"] as? String, "nonexistent")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - Case Sensitivity

    func testHapticHandler_UpperCaseStyle_TreatedAsInvalid() {
        let handler = WebHapticHandler()
        let expectation = XCTestExpectation(description: "haptic uppercase")

        handler.handle(body: ["style": "LIGHT"]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["style"] as? String, "LIGHT")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - Handler Name

    func testHapticHandler_HandlerName() {
        let handler = WebHapticHandler()
        XCTAssertEqual(handler.handlerName, "Haptic")
    }

    // MARK: - Bridge Envelope
    //
    // callNative('haptic', { style }) arrives as { action, params: { style }, callbackId }.
    // These assert the feedback that actually runs, not just the echoed receipt.

    func testHapticHandler_BridgeEnvelope_RunsTheRequestedStyle() {
        let spy = HapticFeedbackSpy()
        let handler = WebHapticHandler(performer: spy)

        let data = handle(handler, body: ["action": "haptic", "callbackId": "c-1", "params": ["style": "heavy"]])

        XCTAssertEqual(data["style"] as? String, "heavy")
        XCTAssertEqual(spy.performed, [.impact(.heavy)])
    }

    func testHapticHandler_EveryStyleRunsItsOwnFeedback_InBothEnvelopeShapes() {
        let expected: [(style: String, feedback: HapticFeedback)] = [
            ("light", .impact(.light)),
            ("medium", .impact(.medium)),
            ("heavy", .impact(.heavy)),
            ("success", .notification(.success)),
            ("warning", .notification(.warning)),
            ("error", .notification(.error)),
            ("selection", .selectionChanged)
        ]

        for (style, feedback) in expected {
            let bodies: [[String: Any]] = [
                ["action": "haptic", "params": ["style": style]],
                ["style": style]
            ]
            for body in bodies {
                let spy = HapticFeedbackSpy()
                let handler = WebHapticHandler(performer: spy)

                let data = handle(handler, body: body)

                XCTAssertEqual(data["style"] as? String, style, "\(body)")
                XCTAssertEqual(spy.performed, [feedback], "\(body)")
            }
        }
    }

    func testHapticHandler_BridgeEnvelope_UnknownStyle_RunsTheDefault() {
        for style in ["nonexistent", "LIGHT", ""] {
            let spy = HapticFeedbackSpy()
            let handler = WebHapticHandler(performer: spy)

            let data = handle(handler, body: ["params": ["style": style]])

            XCTAssertEqual(spy.performed, [.impact(.medium)], "unknown style must run the default")
            XCTAssertEqual(data["style"] as? String, style, "the receipt still echoes what the page asked for")
        }
    }

    func testHapticHandler_BridgeEnvelope_NonStringStyle_RunsAndReportsTheDefault() {
        let values: [Any] = [42, true, NSNull()]

        for value in values {
            let spy = HapticFeedbackSpy()
            let handler = WebHapticHandler(performer: spy)

            let data = handle(handler, body: ["params": ["style": value]])

            XCTAssertEqual(spy.performed, [.impact(.medium)], "a non-string style must run the default")
            XCTAssertEqual(data["style"] as? String, "medium")
        }
    }

    func testHapticHandler_BridgeEnvelope_EmptyParams_RunsTheDefault() {
        // callNative('haptic') sends `params: {}` (Resources/WebBridge.js).
        let spy = HapticFeedbackSpy()
        let handler = WebHapticHandler(performer: spy)

        let data = handle(handler, body: ["action": "haptic", "params": [:]])

        XCTAssertEqual(spy.performed, [.impact(.medium)])
        XCTAssertEqual(data["style"] as? String, "medium")
    }

    func testHapticHandler_ParamsThatIsNotAnObject_FallsBackToTheTopLevelBody() {
        let spy = HapticFeedbackSpy()
        let handler = WebHapticHandler(performer: spy)

        let data = handle(handler, body: ["params": NSNull(), "style": "selection"])

        XCTAssertEqual(spy.performed, [.selectionChanged])
        XCTAssertEqual(data["style"] as? String, "selection")
    }

    func testHapticHandler_OnTheBridgeDispatchQueue_RunsTheRequestedStyle() {
        let spy = HapticFeedbackSpy()
        let handler = WebHapticHandler(performer: spy)
        let expectation = XCTestExpectation(description: "haptic heavy off the main thread")

        // WebJavaScriptBridge calls handler.handle on a global queue; the
        // feedback and the receipt both run on the main thread, in that order.
        DispatchQueue.global(qos: .userInitiated).async {
            handler.handle(body: ["action": "haptic", "params": ["style": "heavy"]]) { result in
                let dict = assertSuccess(result)
                XCTAssertEqual((dict["data"] as? [String: Any])?["style"] as? String, "heavy")
                expectation.fulfill()
            }
        }

        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(spy.performed, [.impact(.heavy)])
    }

    // MARK: - Multiple Rapid Calls

    func testHapticHandler_MultipleRapidCalls() {
        let styles = ["light", "medium", "heavy", "success", "warning", "error", "selection"]

        for style in styles {
            let handler = WebHapticHandler()
            let expectation = XCTestExpectation(description: "haptic rapid \(style)")

            handler.handle(body: ["style": style]) { result in
                let dict = assertSuccess(result)
                guard let data = dict["data"] as? [String: Any] else {
                    XCTFail("Missing data")
                    return
                }
                XCTAssertEqual(data["style"] as? String, style)
                expectation.fulfill()
            }

            wait(for: [expectation], timeout: 2.0)
        }
    }

    // MARK: - Helper

    private func assertHapticStyleReturns(_ style: String) {
        let handler = WebHapticHandler()
        let expectation = XCTestExpectation(description: "haptic \(style)")

        handler.handle(body: ["style": style]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["style"] as? String, style)
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    /// Calls the handler from the test (main) thread and returns the receipt's `data`.
    private func handle(_ handler: WebHapticHandler, body: [String: Any]) -> [String: Any] {
        let expectation = XCTestExpectation(description: "haptic \(body)")
        var data: [String: Any] = [:]

        handler.handle(body: body) { result in
            let dict = assertSuccess(result)
            data = dict["data"] as? [String: Any] ?? [:]
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
        return data
    }
}

/// Records every feedback the handler asks the system to run.
private final class HapticFeedbackSpy: HapticFeedbackPerforming {
    var performed: [HapticFeedback] = []

    func perform(_ feedback: HapticFeedback) {
        performed.append(feedback)
    }
}
