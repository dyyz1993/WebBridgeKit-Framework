//
//  WebSocketEngine.swift
//  WebBridgeKit
//

import Foundation

private final class WebSocketOpenObserver: NSObject, URLSessionWebSocketDelegate {
    private let didOpen: @Sendable (URLSessionWebSocketTask) -> Void

    init(didOpen: @escaping @Sendable (URLSessionWebSocketTask) -> Void) {
        self.didOpen = didOpen
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol negotiatedProtocol: String?) {
        didOpen(webSocketTask)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        // The receive loop handles closure and schedules retries.
    }
}

public actor WebSocketEngine {
    public nonisolated let onMessage: @Sendable (WebSocketMessage) -> Void
    public nonisolated let onStateChange: @Sendable (WebSocketState) -> Void

    private var state: WebSocketState = .disconnected {
        didSet { onStateChange(state) }
    }

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private let configuration: WebSocketConfiguration
    private var reconnectAttempt: Int = 0
    private var pendingMessages: [WebSocketMessage] = []
    private var heartbeatTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var isManualDisconnect: Bool = false

    public init(
        configuration: WebSocketConfiguration,
        onMessage: @escaping @Sendable (WebSocketMessage) -> Void,
        onStateChange: @escaping @Sendable (WebSocketState) -> Void
    ) {
        self.configuration = configuration
        self.onMessage = onMessage
        self.onStateChange = onStateChange
    }

    public var currentState: WebSocketState { state }

    public func connect() async {
        guard state == .disconnected || state == .reconnecting else { return }
        // An explicit connection supersedes any receive loop still in backoff.
        receiveTask?.cancel()
        receiveTask = nil
        isManualDisconnect = false
        reconnectAttempt = 0
        await startConnection()
    }

    private func startConnection() async {
        state = .connecting

        let request = URLRequest(url: configuration.url)
        var urlRequest = request
        for (key, value) in configuration.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        let observer = WebSocketOpenObserver { [weak self] connection in
            Task { await self?.connectionOpened(connection) }
        }
        session = URLSession(configuration: .default, delegate: observer, delegateQueue: nil)
        let connection = session?.webSocketTask(with: urlRequest)
        task = connection
        connection?.resume()
        // resume() only schedules the handshake. .connected, the queue flush and the
        // heartbeat wait for connectionOpened; the receive loop reports a failed one.
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
    }

    private func connectionOpened(_ connection: URLSessionWebSocketTask) async {
        // A stale callback must not promote a newer retry or a cancelled connection.
        guard connection === task, state == .connecting else { return }
        reconnectAttempt = 0
        guard await flushPendingMessages() else { return }
        guard state == .connecting, connection === task else { return }
        state = .connected
        startHeartbeat()
    }

    public func disconnect(code: URLSessionWebSocketTask.CloseCode = .normalClosure) async {
        isManualDisconnect = true
        state = .disconnecting
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: code, reason: nil)
        invalidateConnection()
        state = .disconnected
    }

    private func invalidateConnection() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    public func send(_ message: WebSocketMessage) async throws {
        guard state == .connected, let task = task else {
            if state == .reconnecting || state == .connecting {
                if pendingMessages.count < configuration.messageQueueSize {
                    pendingMessages.append(message)
                    return
                }
            }
            throw WSError.notConnected
        }
        guard let data = message.encode() else {
            throw WSError.encodingFailed
        }
        try await task.send(.data(data))
    }

    /// Sends the queue in order and reports whether it emptied. A message that
    /// cannot be sent goes back to the head, so a later connection resends it.
    private func flushPendingMessages() async -> Bool {
        while !pendingMessages.isEmpty {
            guard let task, state == .connecting else { return false }
            guard let data = pendingMessages[0].encode() else {
                pendingMessages.removeFirst()
                continue
            }
            do {
                try await task.send(.data(data))
            } catch {
                return false
            }
            pendingMessages.removeFirst()
        }
        return true
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(self?.configuration.heartbeatInterval ?? 30) * 1_000_000_000)
                guard !Task.isCancelled else { break }
                try? await self?.task?.send(.string("ping"))
            }
        }
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            do {
                guard let task = task else { return }
                let wsMessage = try await task.receive()
                switch wsMessage {
                case .string(let text):
                    if let data = text.data(using: .utf8),
                       let message = WebSocketMessage.decode(data) {
                        onMessage(message)
                    }
                case .data(let data):
                    if let message = WebSocketMessage.decode(data) {
                        onMessage(message)
                    }
                @unknown default:
                    break
                }
            } catch {
                guard !Task.isCancelled else { return }
                invalidateConnection()
                // Keep the delay in receiveTask so disconnect() can cancel it.
                await reconnectAfterFailure { delay in
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                return
            }
        }
    }

    func reconnectAfterFailure(wait: @Sendable (TimeInterval) async throws -> Void) async {
        guard !isManualDisconnect,
              reconnectAttempt < configuration.reconnectPolicy.maxRetries else {
            state = .disconnected
            return
        }
        state = .reconnecting
        let delay = configuration.reconnectPolicy.interval(for: reconnectAttempt)
        reconnectAttempt += 1
        do {
            try await wait(delay)
        } catch {
            return
        }
        // The actor can process disconnect() while the delay is suspended.
        guard !Task.isCancelled, !isManualDisconnect, state == .reconnecting else { return }
        receiveTask = nil
        await startConnection()
    }
}

public enum WSError: Error, LocalizedError {
    case notConnected
    case encodingFailed
    case invalidURL
    case maxRetriesReached

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "WebSocket is not connected"
        case .encodingFailed: return "Failed to encode message"
        case .invalidURL: return "Invalid WebSocket URL"
        case .maxRetriesReached: return "Maximum reconnect retries reached"
        }
    }
}
