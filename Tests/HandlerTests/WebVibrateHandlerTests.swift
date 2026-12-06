import XCTest
@testable import WebBridgeKit

final class WebVibrateHandlerTests: XCTestCase {

    private var handler: WebVibrateHandler!

    override func setUp() {
        super.setUp()
        handler = WebVibrateHandler()
    }

    override func tearDown() {
        handler = nil
        super.tearDown()
    }

    // MARK: - Default Duration

    func testHandle_DefaultDuration_Returns1000() {
        let expectation = XCTestExpectation(description: "default duration 1000")

        handler.handle(body: [:]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["duration"] as? Int, 1000)
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - Custom Duration

    func testHandle_CustomDuration_ReturnsCustomValue() {
        let expectation = XCTestExpectation(description: "custom duration 500")

        handler.handle(body: ["duration": 500]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["duration"] as? Int, 500)
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - No Duration Key

    func testHandle_NoDurationKey_DefaultsTo1000() {
        let expectation = XCTestExpectation(description: "no duration key defaults to 1000")

        handler.handle(body: ["otherKey": "value"]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["duration"] as? Int, 1000)
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - Large Duration

    func testHandle_LargeDuration_ReturnsLargeValue() {
        let expectation = XCTestExpectation(description: "large duration 5000")

        handler.handle(body: ["duration": 5000]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["duration"] as? Int, 5000)
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - Zero Duration

    func testHandle_ZeroDuration_ReturnsZero() {
        let expectation = XCTestExpectation(description: "zero duration")

        handler.handle(body: ["duration": 0]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["duration"] as? Int, 0)
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - Handler Name

    func testHandler_HandlerName() {
        XCTAssertEqual(handler.handlerName, "Vibrate")
    }

    // MARK: - Bridge Envelope
    //
    // callNative('vibrate', { duration }) arrives as { action, params: { duration }, callbackId }.
    // The spy records every pulse the handler asks for: the immediate one as 0,
    // each delayed one with its delay in milliseconds.

    func testHandle_BridgeEnvelope_RunsTheRequestedDuration_AndRepeatsEverySecond() {
        let spy = VibrationSpy()
        let handler = WebVibrateHandler(performer: spy)

        let data = handle(handler, body: ["action": "vibrate", "callbackId": "c-1", "params": ["duration": 3000]])

        XCTAssertEqual(data["duration"] as? Int, 3000)
        XCTAssertEqual(spy.pulses, [0, 1000, 2000])
    }

    func testHandle_BridgeEnvelope_DoubleTypedNumber_IsReadAsMilliseconds() {
        // JSON numbers cross the bridge as NSNumber; a whole number may be stored as Double.
        let spy = VibrationSpy()
        let handler = WebVibrateHandler(performer: spy)

        let data = handle(handler, body: ["params": ["duration": NSNumber(value: 3000.0)]])

        XCTAssertEqual(data["duration"] as? Int, 3000)
        XCTAssertEqual(spy.pulses, [0, 1000, 2000])
    }

    func testHandle_TopLevelDuration_StillSchedulesItsPulses() {
        let spy = VibrationSpy()
        let handler = WebVibrateHandler(performer: spy)

        let data = handle(handler, body: ["duration": 2000])

        XCTAssertEqual(data["duration"] as? Int, 2000)
        XCTAssertEqual(spy.pulses, [0, 1000])
    }

    func testHandle_BridgeEnvelope_OnlyWholeSecondsRepeat() {
        let bodies: [(duration: Int, pulses: [Int])] = [
            (0, [0]),
            (1000, [0]),
            (1500, [0]),
            (1999, [0]),
            (2000, [0, 1000])
        ]
        for (duration, pulses) in bodies {
            let spy = VibrationSpy()
            let handler = WebVibrateHandler(performer: spy)

            let data = handle(handler, body: ["params": ["duration": duration]])

            XCTAssertEqual(data["duration"] as? Int, duration)
            XCTAssertEqual(spy.pulses, pulses, "duration \(duration)")
        }
    }

    func testHandle_BridgeEnvelope_EmptyParams_RunsTheDefaultOnce() {
        // callNative('vibrate') sends `params: {}`.
        let spy = VibrationSpy()
        let handler = WebVibrateHandler(performer: spy)

        let data = handle(handler, body: ["action": "vibrate", "params": [:]])

        XCTAssertEqual(data["duration"] as? Int, 1000)
        XCTAssertEqual(spy.pulses, [0])
    }

    func testHandle_InvalidDuration_RunsTheDefaultOnce() {
        let bodies: [[String: Any]] = [
            ["params": ["duration": "3000"]],
            ["params": ["duration": NSNumber(value: 3000.5)]],
            ["params": ["duration": -500]],
            ["params": ["duration": true]],
            ["duration": "abc"]
        ]
        for body in bodies {
            let spy = VibrationSpy()
            let handler = WebVibrateHandler(performer: spy)

            let data = handle(handler, body: body)

            XCTAssertEqual(data["duration"] as? Int, 1000, "\(body)")
            XCTAssertEqual(spy.pulses, [0], "\(body)")
        }
    }

    func testHandle_ParamsThatIsNotAnObject_FallsBackToTheTopLevelBody() {
        let spy = VibrationSpy()
        let handler = WebVibrateHandler(performer: spy)

        let data = handle(handler, body: ["params": NSNull(), "duration": 2000])

        XCTAssertEqual(data["duration"] as? Int, 2000)
        XCTAssertEqual(spy.pulses, [0, 1000])
    }

    func testHandle_DurationOverTheCap_IsClampedToAtMostTenPulses() {
        // Every extra pulse is a delayed main-queue block, so one call must
        // not be able to fill the queue.
        let expected = Array(stride(from: 0, to: WebVibrateHandler.maximumDuration, by: WebVibrateHandler.pulseInterval))

        for requested in [60_000, NSNumber(value: 1e18)] as [Any] {
            let spy = VibrationSpy()
            let handler = WebVibrateHandler(performer: spy)

            let data = handle(handler, body: ["params": ["duration": requested]])

            XCTAssertEqual(data["duration"] as? Int, WebVibrateHandler.maximumDuration, "\(requested)")
            XCTAssertEqual(spy.pulses, expected, "\(requested)")
        }
    }

    func testHandle_OnTheBridgeDispatchQueue_RunsTheRequestedDuration() {
        let spy = VibrationSpy()
        let handler = WebVibrateHandler(performer: spy)
        let expectation = XCTestExpectation(description: "vibrate 3000 off the main thread")

        // WebJavaScriptBridge calls handler.handle on a global queue; the
        // pulses and the receipt are all scheduled before the receipt fires.
        DispatchQueue.global(qos: .userInitiated).async {
            handler.handle(body: ["action": "vibrate", "params": ["duration": 3000]]) { result in
                let dict = assertSuccess(result)
                XCTAssertEqual((dict["data"] as? [String: Any])?["duration"] as? Int, 3000)
                expectation.fulfill()
            }
        }

        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(spy.pulses, [0, 1000, 2000])
    }

    // MARK: - Helper

    /// Calls the handler from the test (main) thread and returns the receipt's `data`.
    private func handle(_ handler: WebVibrateHandler, body: [String: Any]) -> [String: Any] {
        let expectation = XCTestExpectation(description: "vibrate \(body)")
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

/// Records every pulse the handler asks for.
private final class VibrationSpy: VibrationPerforming {
    var pulses: [Int] = []

    func vibrate() {
        pulses.append(0)
    }

    func vibrate(afterMilliseconds milliseconds: Int) {
        pulses.append(milliseconds)
    }
}
