//
//  WebFullscreenChange.swift
//  WebBridgeKit
//
//  The one event that tells a page the container's fullscreen state
//  changed. A page hears it for its own `fullscreen` call (`source:
//  "page"`) and when the host moved the container on its own (`source:
//  "host"`): a drag that brought a panel back to its sheet, a control that
//  put the header back, a panel about to close. Without the second half a
//  page kept showing "leave fullscreen" over a panel that was no longer
//  fullscreen, because the action only had the page → host direction.
//

import Foundation

/// Who changed the container's fullscreen state.
public enum WebFullscreenChangeSource: String {
    /// The page, through the `fullscreen` action.
    case page
    /// The host: a drag, a button, the panel closing.
    case host
}

/// The shape of the `onFullscreenChange` event.
public enum WebFullscreenChange {
    /// `window.BarkBridge.receiveEvent` gets this name; the injected script
    /// then dispatches `bark_onFullscreenChange`, like every other event.
    public static let event = "onFullscreenChange"

    /// `{ enabled: Bool, source: "page" | "host" }`: the detail the page
    /// receives.
    public static func payload(enabled: Bool, source: WebFullscreenChangeSource) -> [String: Any] {
        ["enabled": enabled, "source": source.rawValue]
    }
}

public extension WebJavaScriptBridge {
    /// Tells the page that the container's fullscreen state changed for a
    /// reason of its own.
    ///
    /// Call it whenever the host moves a container the page had put in
    /// fullscreen, so the page's own controls follow the container instead
    /// of waiting for a `fullscreen({ enabled: false })` that never comes.
    /// It goes through the same event channel as every other event: a page
    /// that does not listen is not affected.
    func sendFullscreenChange(enabled: Bool, source: WebFullscreenChangeSource = .host) {
        sendEventToJS(event: WebFullscreenChange.event, data: WebFullscreenChange.payload(enabled: enabled, source: source))
    }
}
