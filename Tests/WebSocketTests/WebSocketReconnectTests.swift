import XCTest
@testable import WebBridgeKit

final class WebSocketReconnectTests: XCTestCase {
    private func makeEngine() throws -> WebSocketEngine {
        let url = try XCTUnwrap(URL(string: "ws://127.0.0.1:1"))
        let policy = ReconnectPolicy(maxRetries: 1, baseInterval: 1, maxInterval: 1)
        return WebSocketEngine(
            configuration: WebSocketConfiguration(url: url, reconnectPolicy: policy),
            onMessage: { _ in },
            onStateChange: { state in
                XCTAssertNotEqual(state, .connecting, "A manual disconnect must stop automatic reconnects")
            }
        )
    }

    func testDisconnectDuringBackoffPreventsReconnectEvenIfWaitReturnsNormally() async throws {
        let engine = try makeEngine()
        let didWait = expectation(description: "entered reconnect backoff")
        await engine.reconnectAfterFailure { delay in
            XCTAssertEqual(delay, 1)
            let state = await engine.currentState
            XCTAssertEqual(state, .reconnecting)
            await engine.disconnect()
            didWait.fulfill()
        }
        await fulfillment(of: [didWait], timeout: 1)
        let finalState = await engine.currentState
        XCTAssertEqual(finalState, .disconnected)
    }

    func testDisconnectDuringCancelledWaitStaysDisconnected() async throws {
        let engine = try makeEngine()
        let didWait = expectation(description: "cancelled reconnect backoff")
        await engine.reconnectAfterFailure { _ in
            await engine.disconnect()
            didWait.fulfill()
            throw CancellationError()
        }
        await fulfillment(of: [didWait], timeout: 1)
        let finalState = await engine.currentState
        XCTAssertEqual(finalState, .disconnected)
    }

    func testLateReceiveFailureAfterDisconnectDoesNotScheduleAnotherRetry() async throws {
        let engine = try makeEngine()
        await engine.disconnect()
        await engine.reconnectAfterFailure { _ in
            XCTFail("A late receive failure must not schedule another retry")
        }
        let state = await engine.currentState
        XCTAssertEqual(state, .disconnected)
    }
}
