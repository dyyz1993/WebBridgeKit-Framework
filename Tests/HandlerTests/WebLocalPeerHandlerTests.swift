import XCTest
@testable import WebBridgeKit

final class WebLocalPeerHandlerTests: XCTestCase {
    func testInvalidRoleFailsWithoutStartingTransport() {
        let handler = WebLocalPeerHandler()
        let completed = expectation(description: "invalid role")

        handler.handle(
            body: [
                "params": [
                    "action": "start",
                    "role": "spectator",
                    "room": "ping-pong",
                    "displayName": "Player"
                ]
            ]
        ) { result in
            let response = assertFailure(result)
            XCTAssertEqual(response["code"] as? Int, 400)
            completed.fulfill()
        }

        wait(for: [completed], timeout: 2)
    }

    func testInvalidRoomFailsWithoutStartingTransport() {
        let handler = WebLocalPeerHandler()
        let completed = expectation(description: "invalid room")

        handler.handle(
            body: [
                "params": [
                    "action": "start",
                    "role": "host",
                    "room": "has spaces",
                    "displayName": "Player"
                ]
            ]
        ) { result in
            let response = assertFailure(result)
            XCTAssertEqual(response["code"] as? Int, 400)
            completed.fulfill()
        }

        wait(for: [completed], timeout: 2)
    }

    func testSendRequiresJSONObject() {
        let handler = WebLocalPeerHandler()
        let completed = expectation(description: "invalid message")

        handler.handle(
            body: [
                "params": [
                    "action": "send",
                    "message": "not-an-object"
                ]
            ]
        ) { result in
            let response = assertFailure(result)
            XCTAssertEqual(response["code"] as? Int, 400)
            completed.fulfill()
        }

        wait(for: [completed], timeout: 2)
    }

    func testGetPeersWhenIdleReturnsEmptyList() {
        let handler = WebLocalPeerHandler()
        let completed = expectation(description: "idle peers")

        handler.handle(body: ["params": ["action": "getPeers"]]) { result in
            let response = assertSuccess(result)
            let data = try! XCTUnwrap(response["data"] as? [String: Any])
            XCTAssertEqual(data["peers"] as? [String], [])
            XCTAssertEqual(data["state"] as? String, "idle")
            completed.fulfill()
        }

        wait(for: [completed], timeout: 2)
    }

    func testCloseWhenIdleReturnsIdle() {
        let handler = WebLocalPeerHandler()
        let completed = expectation(description: "idle close")

        handler.handle(body: ["params": ["action": "close"]]) { result in
            let response = assertSuccess(result)
            let data = try! XCTUnwrap(response["data"] as? [String: Any])
            XCTAssertEqual(data["state"] as? String, "idle")
            completed.fulfill()
        }

        wait(for: [completed], timeout: 2)
    }

    func testUnsupportedActionFails() {
        let handler = WebLocalPeerHandler()
        let completed = expectation(description: "unsupported action")

        handler.handle(body: ["params": ["action": "connect"]]) { result in
            let response = assertFailure(result)
            XCTAssertEqual(response["code"] as? Int, 404)
            completed.fulfill()
        }

        wait(for: [completed], timeout: 2)
    }

    func testHandlerNameIsLocalPeer() {
        XCTAssertEqual(WebLocalPeerHandler().handlerName, "LocalPeer")
    }

    func testHostAndGuestConnectAndSustainLowLatencyMessages() throws {
        #if targetEnvironment(simulator)
        // Two peers inside one simulator never complete a Multipeer session; the
        // hosted verification on 2027-01-01 could not connect host and guest there.
        throw XCTSkip("Multipeer Connectivity needs two real devices")
        #endif

        let host = WebLocalPeerHandler()
        let guest = WebLocalPeerHandler()
        let room = "latency-\(UUID().uuidString.prefix(8))"
        let hostConnected = expectation(description: "host connected")
        let guestReceivedMessages = expectation(description: "guest received latency messages")
        let sendsCompleted = expectation(description: "all sends completed")
        let lock = NSLock()
        var receivedCount = 0
        var latenciesMilliseconds: [Double] = []

        host.eventHandler = { event, _ in
            if event == "onLocalPeerConnected" {
                hostConnected.fulfill()
            }
        }
        guest.eventHandler = { event, data in
            guard event == "onLocalPeerMessage",
                  let message = data["message"] as? [String: Any],
                  let sentAt = message["sentAt"] as? UInt64 else { return }
            let latency = Double(DispatchTime.now().uptimeNanoseconds - sentAt) / 1_000_000
            lock.lock()
            receivedCount += 1
            latenciesMilliseconds.append(latency)
            let currentlyReceived = receivedCount
            lock.unlock()
            if currentlyReceived == 100 {
                guestReceivedMessages.fulfill()
            }
        }

        let startGroup = DispatchGroup()
        var hostStartResult: [String: Any]?
        var guestStartResult: [String: Any]?
        startGroup.enter()
        host.handle(
            body: ["params": ["action": "start", "role": "host", "room": room, "displayName": "Latency Host"]]
        ) { result in
            hostStartResult = assertSuccess(result)
            startGroup.leave()
        }
        startGroup.enter()
        guest.handle(
            body: ["params": ["action": "start", "role": "guest", "room": room, "displayName": "Latency Guest"]]
        ) { result in
            guestStartResult = assertSuccess(result)
            startGroup.leave()
        }
        wait(for: [hostConnected], timeout: 30)
        XCTAssertEqual((hostStartResult?["data"] as? [String: Any])?["state"] as? String, "advertising")
        XCTAssertEqual((guestStartResult?["data"] as? [String: Any])?["state"] as? String, "browsing")

        DispatchQueue(label: "local-peer-latency-send").async {
            let sendGroup = DispatchGroup()
            var sendErrors: [String] = []
            for sequence in 0..<100 {
                sendGroup.enter()
                host.handle(
                    body: [
                        "params": [
                            "action": "send",
                            "deliveryMode": "unreliable",
                            "message": [
                                "sequence": sequence,
                                "sentAt": DispatchTime.now().uptimeNanoseconds
                            ]
                        ]
                    ]
                ) { result in
                    let response = result as? [String: Any] ?? [:]
                    if response["success"] as? Bool != true {
                        sendErrors.append(String(describing: response["error"]))
                    }
                    sendGroup.leave()
                }
            }
            _ = sendGroup.wait(timeout: .now() + 10)
            if sendErrors.isEmpty {
                sendsCompleted.fulfill()
            }
        }

        wait(for: [sendsCompleted, guestReceivedMessages], timeout: 30)
        lock.lock()
        XCTAssertEqual(receivedCount, 100)
        let sorted = latenciesMilliseconds.sorted()
        lock.unlock()
        func percentile(_ value: Double) -> Double {
            let rank: Int = Int((Double(sorted.count - 1) * value).rounded(.down))
            let safeRank: Int = max(0, min(sorted.count - 1, rank))
            return sorted[safeRank]
        }
        let p50 = percentile(0.50)
        let p95 = percentile(0.95)
        let p99 = percentile(0.99)
        let maximum = sorted.last ?? 0
        print("WebLocalPeer latency milliseconds: count=100 p50=\(p50) p95=\(p95) p99=\(p99) max=\(maximum)")
        XCTAssertLessThan(p50, 30)
        XCTAssertLessThanOrEqual(p95, 80)
        XCTAssertLessThanOrEqual(p99, 150)

        let hostClosed = expectation(description: "host closed")
        let guestClosed = expectation(description: "guest closed")
        host.handle(body: ["params": ["action": "close"]]) { _ in hostClosed.fulfill() }
        guest.handle(body: ["params": ["action": "close"]]) { _ in guestClosed.fulfill() }
        wait(for: [hostClosed, guestClosed], timeout: 5)
    }
}
