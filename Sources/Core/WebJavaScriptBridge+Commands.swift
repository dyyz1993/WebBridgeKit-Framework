//
//  WebJavaScriptBridge+Commands.swift
//  WebBridgeKit
//

import Foundation

extension WebJavaScriptBridge {
    /// The JavaScript actions the host is allowed to dispatch.
    static let ALLOWED_COMMANDS: Set<String> = [
        "share",
        "getCapabilities",
        "getLocation",
        "requestPermission",
        "getSystemInfo",
        "getNetworkInfo",
        "haptic",
        "vibrate",
        "fullscreen",
        "clipboard",
        "scan",
        "addToHomeScreen",
        "camera",
        "pickImage",
        "pickVideo",
        "captureScreenshot",
        "videoStream",
        "speech",
        "audioLevel",
        "contacts",
        "screen",
        "layout",
        "mirroring",
        "sensors",
        "media",
        "systemExtra",
        "tts",
        "bluetooth",
        "localPeer",
        "file",
        "getPermissionStatus",
        "openSettings",
        "openPage",
        "closePage",
        "getHistory",
        "getPayload",
        "goBack",
        "setModal",
        "gesture",
        "cacheDebug",
        "page",
        "showNotification",
        "photo"
    ]
}
