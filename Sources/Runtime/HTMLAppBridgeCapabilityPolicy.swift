//
//  HTMLAppBridgeCapabilityPolicy.swift
//  WebBridgeKit
//

import Foundation

/// Adopted by native handlers that keep hardware or sensor work alive after
/// the original JavaScript request has completed.
public protocol HTMLAppCapabilityRevocationHandling: AnyObject {
    func htmlAppCapabilityDidRevoke()
}

/// Adopted by handlers that hold per-session state (temporary files, scoped
/// storage). The bridge tells them when the managed HTML app session ends.
public protocol HTMLAppSessionScopedHandling: AnyObject {
    /// The managed app changed (nil when the page is not a managed app).
    func htmlAppSessionDidChange(appID: String?)
    /// The managed session ended; release everything it owned.
    func htmlAppSessionDidEnd(appID: String?)
}

/// The single mapping between JavaScript Bridge actions and managed-PWA
/// capabilities. Actions not listed here remain available to ordinary web
/// pages and do not receive access to protected native data or hardware.
public enum HTMLAppBridgeCapabilityPolicy {
    /// Capability-backed actions outside the V2 controlled set. `getCapabilities`
    /// reports them so pages can detect support without user-agent sniffing.
    /// Every action `capability(for:body:)` maps to a capability must be listed
    /// here or in `controlledAction(for:)`; otherwise the page cannot discover it.
    public static let mediaActions: [String] = [
        "photo", "camera", "file", "pickImage", "pickVideo", "captureScreenshot",
        "bluetooth"
    ]

    public static func controlledAction(for action: String) -> HTMLAppControlledAction? {
        switch action {
        case "haptic": return .haptic
        case "vibrate": return .vibrate
        case "share": return .share
        case "fullscreen": return .fullscreen
        case "clipboard": return .clipboard
        case "getLocation": return .getLocation
        case "addToHomeScreen": return .addToHomeScreen
        case "sensors": return .sensors
        case "audioLevel": return .audioLevel
        case "localPeer": return .localPeer
        default: return nil
        }
    }

    public static func capability(for action: String, body: [String: Any]) -> HTMLAppCapability? {
        switch action {
        case "haptic", "vibrate", "fullscreen": return .displayStatus
        case "bluetooth": return .bluetooth
        case "camera", "videoStream": return .camera
        case "clipboard": return .clipboard
        case "contacts": return .contacts
        case "addToHomeScreen": return .homeScreen
        // gesture/layout/screen：纯容器交互，不涉及用户隐私，免授权
        case "gesture", "layout", "screen": return nil
        case "file": return .fileImport
        case "getLocation": return .location
        case "audioLevel", "speech": return .microphone
        case "localPeer": return .localPeer
        // mirroring：只读投屏状态查询，不涉及用户隐私，免授权
        case "mirroring": return nil
        case "photo": return .photoLibrary
        case "pickImage":
            return parameters(in: body)["source"] as? String == "camera" ? .camera : .photoLibrary
        case "pickVideo":
            return .photoLibrary
        // A screenshot hands the page a picture of itself: the same grant the
        // branded panel already gives "export a file to this page". No iOS
        // system permission is involved, and the user can revoke it.
        case "captureScreenshot":
            return .fileExport
        case "scan": return .scan
        case "sensors": return .motion
        case "share": return .share
        case "showNotification": return .notification
        case "systemExtra":
            switch parameters(in: body)["action"] as? String {
            case "authenticate": return .biometrics
            case "setBadge": return .notification
            case "setTorch": return .camera
            default: return .deviceControl
            }
        case "requestPermission":
            let type = parameters(in: body)["type"] as? String
                ?? parameters(in: body)["permission"] as? String
            return type.flatMap(HTMLAppCapability.init(rawValue:))
        case "media":
            let operation = parameters(in: body)["action"] as? String
            switch operation {
            case "saveImage": return .photoLibrary
            case "saveFile", "uploadFile": return .fileExport
            default: return nil
            }
        default:
            return nil
        }
    }

    public static func isLocalPeerContinuation(action: String, body: [String: Any]) -> Bool {
        guard action == "localPeer" else { return false }
        let subaction = parameters(in: body)["action"] as? String
        return subaction != "start"
    }

    public static func capability(for action: HTMLAppControlledAction) -> HTMLAppCapability {
        switch action {
        case .haptic, .vibrate: return .displayStatus
        case .share: return .share
        case .fullscreen: return .displayStatus
        case .clipboard: return .clipboard
        case .getLocation: return .location
        case .addToHomeScreen: return .homeScreen
        case .sensors: return .motion
        case .audioLevel: return .microphone
        case .localPeer: return .localPeer
        }
    }

    /// Reverse mapping used by request validation and gateway authorization.
    public static func controlledAction(for capability: HTMLAppCapability) -> HTMLAppControlledAction? {
        switch capability {
        case .clipboard: return .clipboard
        case .location: return .getLocation
        case .motion: return .sensors
        case .microphone: return .audioLevel
        case .localPeer: return .localPeer
        default: return nil
        }
    }

    /// Grant-based capabilities require explicit reusable consent so a signed
    /// declaration cannot become blanket access to user data.
    public static func isGrantBasedAction(_ action: HTMLAppControlledAction) -> Bool {
        switch action {
        case .clipboard, .getLocation, .sensors, .audioLevel, .localPeer: return true
        case .haptic, .vibrate, .share, .fullscreen, .addToHomeScreen: return false
        }
    }

    /// Every capability an action may touch, regardless of parameters. Used to
    /// route revocations: `pickImage` can use either the library or the camera.
    public static func affectedCapabilities(for action: String) -> [HTMLAppCapability] {
        if action == "pickImage" { return [.photoLibrary, .camera] }
        if action == "pickVideo" { return [.photoLibrary] }
        return [capability(for: action, body: [:])].compactMap { $0 }
    }

    private static func parameters(in body: [String: Any]) -> [String: Any] {
        body["params"] as? [String: Any] ?? body
    }
}
