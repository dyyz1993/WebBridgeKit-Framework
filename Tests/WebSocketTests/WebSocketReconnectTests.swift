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

extension WebSocketReconnectTests {
    func testFailedHandshakesStopAtRetryLimitAndAllowFreshConnect() async throws {
        let url = try XCTUnwrap(URL(string: "ws://127.0.0.1:1"))
        let policy = ReconnectPolicy(maxRetries: 1, baseInterval: 0.05, maxInterval: 0.05)
        let starts = expectation(description: "one initial connection and one retry")
        starts.expectedFulfillmentCount = 2
        starts.assertForOverFulfill = true
        let stopped = expectation(description: "retry limit reached")
        let engine = WebSocketEngine(
            configuration: WebSocketConfiguration(url: url, reconnectPolicy: policy),
            onMessage: { _ in },
            onStateChange: { state in
                if state == .connecting { starts.fulfill() }
                if state == .disconnected { stopped.fulfill() }
            }
        )
        // Consume the previous cycle's only retry. Explicit connect gets a fresh budget.
        await engine.reconnectAfterFailure { _ in throw CancellationError() }
        await engine.connect()
        await fulfillment(of: [starts, stopped], timeout: 5, enforceOrder: true)
        let state = await engine.currentState
        XCTAssertEqual(state, .disconnected)
        if state != .disconnected { await engine.disconnect() }
    }

    func testZeroRetriesSkipsBackoff() async throws {
        let url = try XCTUnwrap(URL(string: "ws://127.0.0.1:1"))
        let engine = WebSocketEngine(
            configuration: WebSocketConfiguration(url: url, reconnectPolicy: ReconnectPolicy(maxRetries: 0)),
            onMessage: { _ in },
            onStateChange: { state in XCTAssertEqual(state, .disconnected) }
        )
        await engine.reconnectAfterFailure { _ in XCTFail("Retries are disabled") }
        let state = await engine.currentState
        XCTAssertEqual(state, .disconnected)
    }
}
