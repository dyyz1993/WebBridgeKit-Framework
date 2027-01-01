//
//  WebSocketHandshakeTests.swift
//  WebBridgeKitTests
//

import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import WebBridgeKit

/// A single-connection WebSocket server on BSD sockets. A test decides exactly
/// when (or whether) the handshake is answered, which URLSession cannot be told.
private final class HandshakeServer: @unchecked Sendable {
    struct Frame: Sendable {
        let opcode: UInt8
        let payload: Data
        let receivedAt: Date
    }

    struct Snapshot: Sendable {
        let frames: [Frame]
        let openSentAt: Date?
    }

    enum Mode: Sendable {
        /// Accept TCP, read the request, never answer.
        case silent
        /// Answer the upgrade with an HTTP error.
        case reject
        /// Answer 101 after the delay.
        case acceptAfter(TimeInterval)
    }

    enum ServerError: Error { case socket }

    private static let textOpcode: UInt8 = 0x1
    private static let binaryOpcode: UInt8 = 0x2
    private static let websocketGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    private let lock = NSLock()
    private let mode: Mode
    private var frames: [Frame] = []
    private var openSentAt: Date?
    private var listenFD: Int32 = -1
    private var connectionFD: Int32 = -1
    private(set) var port: UInt16 = 0

    init(mode: Mode) {
        self.mode = mode
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServerError.socket }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            close(fd)
            throw ServerError.socket
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var named = sockaddr_in()
        let gotName = withUnsafeMutablePointer(to: &named) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard gotName == 0 else {
            close(fd)
            throw ServerError.socket
        }
        port = UInt16(bigEndian: named.sin_port)
        lock.lock()
        listenFD = fd
        lock.unlock()
        Thread.detachNewThread { [self] in serve() }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        // shutdown wakes the thread blocked in accept or recv; that thread closes.
        if listenFD >= 0 { shutdown(listenFD, SHUT_RDWR) }
        if connectionFD >= 0 { shutdown(connectionFD, SHUT_RDWR) }
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(frames: frames, openSentAt: openSentAt)
    }

    func textFrames() -> [Frame] {
        snapshot().frames.filter { $0.opcode == Self.textOpcode }
    }

    /// Methods of the binary JSON requests received, in arrival order.
    func receivedMethods() -> [String] {
        snapshot().frames
            .filter { $0.opcode == Self.binaryOpcode }
            .compactMap { frame in
                (try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])?["method"] as? String
            }
    }

    /// Called on the server thread with the total frame count after each frame.
    var onFrame: ((Int) -> Void)?

    private func record(_ frame: Frame) {
        lock.lock()
        frames.append(frame)
        let count = frames.count
        lock.unlock()
        onFrame?(count)
    }

    private func serve() {
        let fd = accept(listenFD, nil, nil)
        lock.lock()
        if fd >= 0 { connectionFD = fd }
        lock.unlock()
        guard fd >= 0 else { return finishListen() }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var buffer: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        let headerEnd = Array("\r\n\r\n".utf8)
        var headerLength = -1
        while headerLength < 0 {
            let count = recv(fd, &chunk, chunk.count, 0)
            guard count > 0 else { finish(fd); return }
            buffer.append(contentsOf: chunk[0..<count])
            headerLength = Self.range(of: headerEnd, in: buffer)
        }
        let request = String(decoding: buffer[0..<headerLength], as: UTF8.self)
        var rest = Array(buffer[(headerLength + headerEnd.count)...])

        switch mode {
        case .silent:
            break
        case .reject:
            let response = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            guard Self.write(response, to: fd) else { finish(fd); return }
        case .acceptAfter(let delay):
            // Hold the 101 back for `delay` without a sleep call (architecture Rule 3).
            let gate = DispatchSemaphore(value: 0)
            _ = gate.wait(timeout: DispatchTime.now() + delay)
            guard let key = Self.headerValue("Sec-WebSocket-Key", in: request) else { finish(fd); return }
            let digest = Insecure.SHA1.hash(data: Data((key + Self.websocketGUID).utf8))
            let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
            guard Self.write(response, to: fd) else { finish(fd); return }
            lock.lock()
            openSentAt = Date()
            lock.unlock()
        }
        readFrames(fd, initial: rest)
    }

    private func readFrames(_ fd: Int32, initial: [UInt8]) {
        var buffer = initial
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            while let (frame, consumed) = Self.nextFrame(in: buffer) {
                buffer.removeFirst(consumed)
                record(frame)
            }
            let count = recv(fd, &chunk, chunk.count, 0)
            guard count > 0 else { finish(fd); return }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    private func finish(_ fd: Int32) {
        lock.lock()
        connectionFD = -1
        lock.unlock()
        close(fd)
    }

    private func finishListen() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    private static func write(_ text: String, to fd: Int32) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBytes { raw in
            send(fd, raw.baseAddress, bytes.count, 0) == bytes.count
        }
    }

    private static func headerValue(_ name: String, in request: String) -> String? {
        for line in request.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == name.lowercased() else { continue }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func range(of needle: [UInt8], in haystack: [UInt8]) -> Int {
        guard haystack.count >= needle.count else { return -1 }
        for start in 0...(haystack.count - needle.count) {
            if Array(haystack[start..<(start + needle.count)]) == needle { return start }
        }
        return -1
    }

    /// The first complete frame in a buffer and how many bytes it occupies.
    /// Client frames are masked.
    private static func nextFrame(in data: [UInt8]) -> (Frame, Int)? {
        guard data.count >= 2 else { return nil }
        let opcode = data[0] & 0x0F
        let masked = data[1] & 0x80 != 0
        var length = Int(data[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard data.count >= 4 else { return nil }
            length = Int(data[2]) << 8 | Int(data[3])
            offset = 4
        } else if length == 127 {
            guard data.count >= 10 else { return nil }
            length = data[2..<10].reduce(0) { $0 << 8 | Int($1) }
            offset = 10
        }
        var maskKey: [UInt8] = []
        if masked {
            guard data.count >= offset + 4 else { return nil }
            maskKey = Array(data[offset..<(offset + 4)])
            offset += 4
        }
        guard data.count >= offset + length else { return nil }
        var payload = Data(data[offset..<(offset + length)])
        if masked {
            for index in 0..<payload.count { payload[index] ^= maskKey[index % 4] }
        }
        return (Frame(opcode: opcode, payload: payload, receivedAt: Date()), offset + length)
    }
}

/// `.connected` must be reported only once the handshake has completed.
final class WebSocketHandshakeTests: XCTestCase {
    private final class StateLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(state: WebSocketState, at: Date)] = []

        func append(_ state: WebSocketState) {
            lock.lock()
            entries.append((state, Date()))
            lock.unlock()
        }

        var states: [WebSocketState] {
            lock.lock()
            defer { lock.unlock() }
            return entries.map(\.state)
        }

        var dates: [Date] {
            lock.lock()
            defer { lock.unlock() }
            return entries.map(\.at)
        }

        func count(of state: WebSocketState) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return entries.filter { $0.state == state }.count
        }
    }

    private func startServer(_ mode: HandshakeServer.Mode) throws -> HandshakeServer {
        let server = HandshakeServer(mode: mode)
        try server.start()
        addTeardownBlock { server.stop() }
        return server
    }

    private func makeEngine(
        port: UInt16,
        heartbeatInterval: TimeInterval = 30,
        onState: @escaping @Sendable (WebSocketState) -> Void = { _ in }
    ) -> WebSocketEngine {
        let policy = ReconnectPolicy(maxRetries: 0, baseInterval: 0.05, maxInterval: 0.05)
        let configuration = WebSocketConfiguration(
            url: URL(string: "ws://127.0.0.1:\(port)")!,
            reconnectPolicy: policy,
            heartbeatInterval: heartbeatInterval
        )
        return WebSocketEngine(configuration: configuration, onMessage: { _ in }, onStateChange: onState)
    }

    private func request(_ method: String) -> WebSocketMessage {
        .request(id: "id-\(method)", method: method, params: [:])
    }

    /// Fulfils once the server has received `count` frames; bounded on purpose.
    private func framesArrived(_ server: HandshakeServer, count: Int) -> XCTestExpectation {
        let arrived = expectation(description: "\(count) frames arrived")
        server.onFrame = { received in
            if received == count { arrived.fulfill() }
        }
        return arrived
    }

    // MARK: - before the handshake completes

    func testRejectedHandshakeNeverReportsConnected() async throws {
        let server = try startServer(.reject)
        let log = StateLog()
        let settled = expectation(description: "gives up without a retry")
        let engine = makeEngine(port: server.port) { state in
            log.append(state)
            if state == .disconnected { settled.fulfill() }
        }

        await engine.connect()
        await fulfillment(of: [settled], timeout: 10)

        XCTAssertEqual(log.states, [.connecting, .disconnected])
        let state = await engine.currentState
        XCTAssertEqual(state, .disconnected)
    }

    func testSilentPeerKeepsStateConnectingWhileHandshakeIsPending() async throws {
        let server = try startServer(.silent)
        let log = StateLog()
        let change = expectation(description: "no state change while the handshake pends")
        change.isInverted = true
        let engine = makeEngine(port: server.port) { state in
            log.append(state)
            // Observe only the first change. Explicit disconnect emits two states.
            if log.states.count == 2 { change.fulfill() }
        }

        await engine.connect()
        let immediately = await engine.currentState
        XCTAssertEqual(immediately, .connecting)
        await fulfillment(of: [change], timeout: 1.0)
        let later = await engine.currentState
        XCTAssertEqual(later, .connecting)
        XCTAssertEqual(log.states, [.connecting])

        await engine.disconnect()
        XCTAssertEqual(log.states, [.connecting, .disconnecting, .disconnected])
    }

    // MARK: - after the handshake completes

    func testConnectedIsReportedOnceAfterHandshakeAndQueuedMessagesFlushInOrder() async throws {
        let server = try startServer(.acceptAfter(0.3))
        let log = StateLog()
        let connected = expectation(description: "connected")
        connected.assertForOverFulfill = true
        let again = expectation(description: "no second .connected")
        again.isInverted = true
        let engine = makeEngine(port: server.port) { state in
            log.append(state)
            if state == .connected {
                connected.fulfill()
                if log.count(of: .connected) > 1 { again.fulfill() }
            }
        }

        let arrived = framesArrived(server, count: 3)
        await engine.connect()
        for index in 1...3 { try await engine.send(request("m\(index)")) }
        await fulfillment(of: [connected], timeout: 10)
        await fulfillment(of: [arrived], timeout: 5)

        XCTAssertEqual(server.receivedMethods(), ["m1", "m2", "m3"])
        await fulfillment(of: [again], timeout: 0.3)
        XCTAssertEqual(log.states, [.connecting, .connected])
        let snapshot = server.snapshot()
        guard let opened = snapshot.openSentAt, let connectedAt = log.dates.last else {
            return XCTFail("Missing handshake or connected timestamp")
        }
        XCTAssertGreaterThanOrEqual(connectedAt, opened, ".connected was reported before the server answered 101")
    }

    func testHeartbeatStartsOnlyAfterHandshakeCompletes() async throws {
        let server = try startServer(.acceptAfter(1.5))
        let engine = makeEngine(port: server.port, heartbeatInterval: 1.0) { _ in }

        let pingsArrived = framesArrived(server, count: 2)
        await engine.connect()
        await fulfillment(of: [pingsArrived], timeout: 15)

        let pings = server.textFrames()
        guard let opened = server.snapshot().openSentAt, let first = pings.first?.receivedAt else {
            return XCTFail("No heartbeat frame arrived")
        }
        XCTAssertGreaterThanOrEqual(pings.count, 2, "Heartbeat stopped after its first ping")
        XCTAssertGreaterThanOrEqual(
            first.timeIntervalSince(opened), 0.5,
            "A heartbeat was scheduled before the handshake completed"
        )
    }

    // MARK: - cancelled handshake

    func testDisconnectDuringHandshakeCancelsCleanly() async throws {
        let server = try startServer(.acceptAfter(1.0))
        let log = StateLog()
        let late = expectation(description: "no .connected after the handshake was cancelled")
        late.isInverted = true
        let engine = makeEngine(port: server.port) { state in
            log.append(state)
            if state == .connected { late.fulfill() }
        }

        await engine.connect()
        try await engine.send(request("queued"))
        await engine.disconnect()
        XCTAssertEqual(log.states, [.connecting, .disconnecting, .disconnected])

        // Outlive the server's late 101.
        await fulfillment(of: [late], timeout: 2.5)
        XCTAssertEqual(log.states, [.connecting, .disconnecting, .disconnected], "A cancelled handshake reported .connected")
        let state = await engine.currentState
        XCTAssertEqual(state, .disconnected)
        XCTAssertEqual(server.snapshot().frames.count, 0, "A queued message left after the disconnect")
    }
}
