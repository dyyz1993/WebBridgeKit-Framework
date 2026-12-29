import XCTest
@testable import WebBridgeKit

final class WebSpeechSynthesisHandlerTests: XCTestCase {

    // MARK: - Speak Action

    func testSpeechSynthesisHandler_Speak_ReturnsSpeaking() {
        let playback = RecordingSpeechPlayback()
        let handler = WebSpeechSynthesisHandler(playback: playback)
        let expectation = XCTestExpectation(description: "tts speak")

        handler.handle(body: ["params": ["action": "speak", "text": "hello", "lang": "en-US", "rate": Float(0.65)]]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["status"] as? String, "speaking")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(playback.events, [.play("hello", "en-US", 0.65)])
    }

    func testSpeechSynthesisHandler_Speak_EmptyText_ReturnsSpeaking() {
        let playback = RecordingSpeechPlayback()
        let handler = WebSpeechSynthesisHandler(playback: playback)
        let expectation = XCTestExpectation(description: "tts speak empty")

        handler.handle(body: ["params": ["action": "speak"]]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["status"] as? String, "speaking")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(playback.events, [.play("", "zh-CN", 0.5)])
    }

    func testSpeechSynthesisHandler_Speak_DefaultLang() {
        let playback = RecordingSpeechPlayback()
        let handler = WebSpeechSynthesisHandler(playback: playback)
        let expectation = XCTestExpectation(description: "tts default lang")

        handler.handle(body: ["params": ["action": "speak", "text": "test"]]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["status"] as? String, "speaking")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(playback.events, [.play("test", "zh-CN", 0.5)])
    }

    func testSpeakInterruptsPreviousUtteranceBeforePlayingNext() {
        let playback = RecordingSpeechPlayback()
        playback.play(text: "first", language: "en-US", rate: 0.5)
        let handler = WebSpeechSynthesisHandler(playback: playback)
        let answered = expectation(description: "replacement speech")

        handler.handle(body: ["action": "speak", "text": "next"]) { result in
            let dict = assertSuccess(result)
            XCTAssertEqual((dict["data"] as? [String: Any])?["status"] as? String, "speaking")
            answered.fulfill()
        }

        wait(for: [answered], timeout: 2.0)
        XCTAssertEqual(playback.events, [.play("first", "en-US", 0.5), .stop, .play("next", "zh-CN", 0.5)])
    }

    // MARK: - Stop Action

    func testSpeechSynthesisHandler_Stop_ReturnsStopped() {
        let playback = RecordingSpeechPlayback()
        let handler = WebSpeechSynthesisHandler(playback: playback)
        let expectation = XCTestExpectation(description: "tts stop")

        handler.handle(body: ["params": ["action": "stop"]]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["status"] as? String, "stopped")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(playback.events, [.stop])
    }

    func testSpeechSynthesisHandler_StopWithoutSpeak_ReturnsStopped() {
        let playback = RecordingSpeechPlayback()
        let handler = WebSpeechSynthesisHandler(playback: playback)
        let expectation = XCTestExpectation(description: "tts stop without speak")

        handler.handle(body: ["params": ["action": "stop"]]) { result in
            let dict = assertSuccess(result)
            guard let data = dict["data"] as? [String: Any] else {
                XCTFail("Missing data")
                return
            }
            XCTAssertEqual(data["status"] as? String, "stopped")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(playback.events, [.stop])
    }

    // MARK: - Unsupported Actions

    func testSpeechSynthesisHandler_Pause_ReturnsError() {
        let handler = WebSpeechSynthesisHandler()
        let expectation = XCTestExpectation(description: "tts pause error")

        handler.handle(body: ["params": ["action": "pause"]]) { result in
            let dict = assertFailure(result)
            XCTAssertNotNil(dict["error"])
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    func testSpeechSynthesisHandler_Resume_ReturnsError() {
        let handler = WebSpeechSynthesisHandler()
        let expectation = XCTestExpectation(description: "tts resume error")

        handler.handle(body: ["params": ["action": "resume"]]) { result in
            let dict = assertFailure(result)
            XCTAssertNotNil(dict["error"])
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - Handler Name

    func testSpeechSynthesisHandler_HandlerName() {
        let handler = WebSpeechSynthesisHandler()
        XCTAssertEqual(handler.handlerName, "SpeechSynthesis")
    }

    // MARK: - Speak Then Stop

    func testSpeechSynthesisHandler_SpeakThenStop() {
        let playback = RecordingSpeechPlayback()
        let handler = WebSpeechSynthesisHandler(playback: playback)
        let speakExp = XCTestExpectation(description: "tts speak then stop")
        let stopExp = XCTestExpectation(description: "tts stop after speak")

        handler.handle(body: ["params": ["action": "speak", "text": "test"]]) { result in
            let dict = assertSuccess(result)
            XCTAssertEqual((dict["data"] as? [String: Any])?["status"] as? String, "speaking")
            speakExp.fulfill()
        }

        wait(for: [speakExp], timeout: 2.0)

        handler.handle(body: ["params": ["action": "stop"]]) { result in
            let dict = assertSuccess(result)
            XCTAssertEqual((dict["data"] as? [String: Any])?["status"] as? String, "stopped")
            stopExp.fulfill()
        }

        wait(for: [stopExp], timeout: 2.0)
        XCTAssertEqual(playback.events, [.play("test", "zh-CN", 0.5), .stop])
    }
}
