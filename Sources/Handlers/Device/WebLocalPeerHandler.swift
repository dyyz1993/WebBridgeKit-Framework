import Foundation
import MultipeerConnectivity

public final class WebLocalPeerHandler: BaseWebNativeHandler {
    private enum Role: String {
        case host
        case guest
    }

    private enum SessionState: String {
        case idle
        case advertising
        case browsing
        case connected
    }

    private static let serviceType = "drel-peer"
    private static let maximumMessageSize = 64 * 1024

    private var role: Role?
    private var room: String?
    private var state: SessionState = .idle
    private var peerID: MCPeerID?
    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?

    var eventHandler: ((String, [String: Any]) -> Void)?

    public override init() {
        super.init()
    }

    deinit {
        let session = self.session
        let advertiser = self.advertiser
        let browser = self.browser
        DispatchQueue.main.async {
            advertiser?.stopAdvertisingPeer()
            browser?.stopBrowsingForPeers()
            session?.disconnect()
        }
    }

    public override func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
        let params = body["params"] as? [String: Any] ?? body
        let action = params["action"] as? String ?? ""

        switch action {
        case "start":
            start(params: params, completion: completion)
        case "send":
            send(params: params, completion: completion)
        case "getPeers":
            getPeers(completion: completion)
        case "close":
            close(completion: completion)
        default:
            reject(
                error: "Unsupported action: \(action.isEmpty ? "missing" : action)",
                code: 404,
                completion: completion
            )
        }
    }

    public func htmlAppCapabilityDidRevoke() {
        DispatchQueue.main.async { [weak self] in
            self?.stopSession()
            self?.emit(event: "onLocalPeerAccessRevoked", data: ["status": "revoked"])
        }
    }

    private func start(params: [String: Any], completion: @escaping (Any) -> Void) {
        let selectedRole: Role
        let selectedRoom: String
        let displayName: String
        do {
            selectedRole = try Self.validateRole(params)
            selectedRoom = try Self.validateRoom(params)
            displayName = try Self.validateDisplayName(params)
        } catch {
            reject(error: error.localizedDescription, code: 400, completion: completion)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.state != .idle {
                self.reject(error: "A local peer session is already active", code: 409, completion: completion)
                return
            }

            let identity = MCPeerID(displayName: displayName)
            let activeSession = MCSession(
                peer: identity,
                securityIdentity: nil,
                encryptionPreference: .required
            )
            activeSession.delegate = self
            self.peerID = identity
            self.session = activeSession
            self.role = selectedRole
            self.room = selectedRoom

            if selectedRole == .host {
                let activeAdvertiser = MCNearbyServiceAdvertiser(
                    peer: identity,
                    discoveryInfo: ["room": selectedRoom, "role": "host"],
                    serviceType: Self.serviceType
                )
                activeAdvertiser.delegate = self
                activeAdvertiser.startAdvertisingPeer()
                self.advertiser = activeAdvertiser
                self.state = .advertising
            } else {
                let activeBrowser = MCNearbyServiceBrowser(peer: identity, serviceType: Self.serviceType)
                activeBrowser.delegate = self
                activeBrowser.startBrowsingForPeers()
                self.browser = activeBrowser
                self.state = .browsing
            }

            self.emit(
                event: "onLocalPeerStateChange",
                data: ["state": self.state.rawValue]
            )
            self.resolve(
                [
                    "state": self.state.rawValue,
                    "role": selectedRole.rawValue,
                    "room": selectedRoom,
                    "serviceType": Self.serviceType
                ],
                completion: completion
            )
        }
    }

    private func send(params: [String: Any], completion: @escaping (Any) -> Void) {
        let message: [String: Any]
        let deliveryMode: String
        do {
            message = try Self.validateMessage(params)
            deliveryMode = try Self.validateDeliveryMode(params)
        } catch {
            reject(error: error.localizedDescription, code: 400, completion: completion)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, let session = self.session, !session.connectedPeers.isEmpty else {
                self?.reject(error: "No connected local peers", code: 409, completion: completion)
                return
            }

            do {
                let payload = try JSONSerialization.data(withJSONObject: ["message": message])
                let mode = deliveryMode == "unreliable" ? MCSessionSendDataMode.unreliable : .reliable
                for peer in session.connectedPeers {
                    try session.send(payload, toPeers: [peer], with: mode)
                }
                self.resolve(["sent": session.connectedPeers.count], completion: completion)
            } catch {
                self.reject(error: error.localizedDescription, code: 500, completion: completion)
            }
        }
    }

    private func getPeers(completion: @escaping (Any) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let peers = self.session?.connectedPeers.map(\.displayName) ?? []
            self.resolve(["peers": peers, "state": self.state.rawValue], completion: completion)
        }
    }

    private func close(completion: @escaping (Any) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stopSession()
            self.resolve(["state": self.state.rawValue], completion: completion)
        }
    }

    private func stopSession() {
        advertiser?.stopAdvertisingPeer()
        advertiser = nil
        browser?.stopBrowsingForPeers()
        browser = nil
        session?.disconnect()
        session?.delegate = nil
        session = nil
        peerID = nil
        role = nil
        room = nil
        state = .idle
    }

    private static func validateRole(_ params: [String: Any]) throws -> Role {
        guard let value = params["role"] as? String,
              let role = Role(rawValue: value.lowercased()) else {
            throw BridgeError.parameterInvalid(
                action: "localPeer",
                param: "role",
                reason: "must be host or guest"
            )
        }
        return role
    }

    private static func validateRoom(_ params: [String: Any]) throws -> String {
        guard let value = params["room"] as? String,
              1...64 ~= value.utf8.count,
              value.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e }) else {
            throw BridgeError.parameterInvalid(
                action: "localPeer",
                param: "room",
                reason: "must be 1-64 printable ASCII characters"
            )
        }
        return value
    }

    private static func validateDisplayName(_ params: [String: Any]) throws -> String {
        guard let value = params["displayName"] as? String,
              1...63 ~= value.utf8.count else {
            throw BridgeError.parameterInvalid(
                action: "localPeer",
                param: "displayName",
                reason: "must be 1-63 UTF-8 bytes"
            )
        }
        return value
    }

    private static func validateMessage(_ params: [String: Any]) throws -> [String: Any] {
        guard let value = params["message"] as? [String: Any],
              JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              data.count <= maximumMessageSize else {
            throw BridgeError.parameterInvalid(
                action: "localPeer",
                param: "message",
                reason: "must be a JSON object no larger than 64 KiB"
            )
        }
        return value
    }

    private static func validateDeliveryMode(_ params: [String: Any]) throws -> String {
        guard let value = params["deliveryMode"] as? String else { return "reliable" }
        let normalizedValue = value.lowercased()
        guard ["reliable", "unreliable"].contains(normalizedValue) else {
            throw BridgeError.parameterInvalid(
                action: "localPeer",
                param: "deliveryMode",
                reason: "must be reliable or unreliable"
            )
        }
        return normalizedValue
    }

    private func emit(event: String, data: [String: Any]) {
        eventHandler?(event, data)
        sendEventToJS(event: event, data: data)
    }
}

extension WebLocalPeerHandler: MCSessionDelegate {
    public func session(
        _ session: MCSession,
        peer peerID: MCPeerID,
        didChange state: MCSessionState
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if state == .connected {
                self.state = .connected
            } else if self.state == .connected && session.connectedPeers.isEmpty {
                self.state = self.role == .host ? .advertising : .browsing
            }
            self.emit(
                event: state == .connected ? "onLocalPeerConnected" : "onLocalPeerDisconnected",
                data: [
                    "peer": peerID.displayName,
                    "state": state.rawValue,
                    "sessionState": self.state.rawValue
                ]
            )
        }
    }

    public func session(
        _ session: MCSession,
        didReceive data: Data,
        fromPeer peerID: MCPeerID
    ) {
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = envelope["message"] else {
            emit(event: "onLocalPeerError", data: ["reason": "invalidMessage"])
            return
        }
        emit(
            event: "onLocalPeerMessage",
            data: ["peer": peerID.displayName, "message": message]
        )
    }

    public func session(
        _ session: MCSession,
        didReceive stream: InputStream,
        withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {}

    public func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {}

    public func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {}

    public func session(
        _ session: MCSession,
        didReceiveCertificate certificate: [Any]?,
        fromPeer peerID: MCPeerID,
        certificateHandler: @escaping (Bool) -> Void
    ) {
        certificateHandler(true)
    }
}

extension WebLocalPeerHandler: MCNearbyServiceAdvertiserDelegate {
    public func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let context,
                  let payload = try? JSONSerialization.jsonObject(with: context) as? [String: Any],
                  payload["room"] as? String == self.room else {
                invitationHandler(false, nil)
                return
            }
            invitationHandler(true, self.session)
        }
    }

    public func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didNotStartAdvertisingPeer error: Error
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.stopSession()
            self?.emit(
                event: "onLocalPeerError",
                data: ["reason": "advertisingFailed", "message": error.localizedDescription]
            )
        }
    }
}

extension WebLocalPeerHandler: MCNearbyServiceBrowserDelegate {
    public func browser(
        _ browser: MCNearbyServiceBrowser,
        foundPeer peerID: MCPeerID,
        withDiscoveryInfo info: [String: String]?
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  info?["room"] == self.room,
                  info?["role"] == "host",
                  let session = self.session else { return }
            self.emit(
                event: "onLocalPeerFound",
                data: ["peer": peerID.displayName, "room": self.room ?? ""]
            )
            let context = (try? JSONSerialization.data(withJSONObject: ["room": self.room ?? ""])) ?? Data()
            browser.invitePeer(peerID, to: session, withContext: context, timeout: 30)
        }
    }

    public func browser(
        _ browser: MCNearbyServiceBrowser,
        lostPeer peerID: MCPeerID
    ) {
        emit(event: "onLocalPeerLost", data: ["peer": peerID.displayName])
    }

    public func browser(
        _ browser: MCNearbyServiceBrowser,
        didNotStartBrowsingForPeers error: Error
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.stopSession()
            self?.emit(
                event: "onLocalPeerError",
                data: ["reason": "browsingFailed", "message": error.localizedDescription]
            )
        }
    }
}
