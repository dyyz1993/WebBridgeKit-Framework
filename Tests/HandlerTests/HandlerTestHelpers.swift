import XCTest
@testable import WebBridgeKit

func assertSuccess(_ result: Any) -> [String: Any] {
    guard let dict = result as? [String: Any] else {
        XCTFail("Result is not a dictionary")
        return [:]
    }
    XCTAssertEqual(dict["success"] as? Bool, true)
    return dict
}

func assertFailure(_ result: Any) -> [String: Any] {
    guard let dict = result as? [String: Any] else {
        XCTFail("Result is not a dictionary")
        return [:]
    }
    XCTAssertEqual(dict["success"] as? Bool, false)
    return dict
}

final class RecordingSpeechPlayback: SpeechPlayback {
    enum Event: Equatable {
        case play(String, String, Float)
        case stop
    }

    private(set) var events: [Event] = []
    private(set) var isSpeaking = false

    func play(text: String, language: String, rate: Float) {
        events.append(.play(text, language, rate))
        isSpeaking = true
    }

    func stop() {
        events.append(.stop)
        isSpeaking = false
    }
}
