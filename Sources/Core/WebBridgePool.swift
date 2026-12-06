//
//  WebBridgePool.swift
//  WebBridgeKit
//
//  Created by Claude on 2025-01-15.
//  Copyright © 2025年 WebBridgeKit. All rights reserved.
//

import Foundation
import WebKit

// Framework imports

/// Bridge 预热池 - 单例模式
/// 负责 Bridge 实例和 Configuration 的预热与复用
public class WebBridgePool {

    // MARK: - Singleton

    public static let shared = WebBridgePool()

    private init() {
        setupWarmConfiguration()
    }

    // MARK: - Properties

    /// 预热的 Bridge 实例
    private var warmBridge: WebJavaScriptBridge?

    /// 预热的 Configuration
    private var warmConfiguration: WKWebViewConfiguration?

    /// 预热的 Bridge 脚本
    private var preheatedUserScript: WKUserScript?

    /// 线程安全锁
    private let lock = NSLock()

    // MARK: - 预热

    /// 预热 Bridge（在应用启动时调用）
    /// - Parameter completion: 完成回调
    public func warmup(completion: (() -> Void)? = nil) {
        // 在后台线程预热
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else {
                completion?()
                return
            }

            // 1. 创建 Bridge 实例
            let bridge = WebJavaScriptBridge()

            // 2. 预创建常用 Handler
            let commonHandlers = [
                "getSystemInfo", "share", "clipboard",
                "haptic", "vibrate", "getNetworkInfo",
                "openPage", "closePage"
            ]

            for handlerName in commonHandlers {
                _ = bridge.getHandler(for: handlerName)
            }

            self.lock.lock()
            self.warmBridge = bridge
            self.lock.unlock()

            WebBridgeLogger.shared.log(.info, "[OK] [WebBridgePool] Bridge warmed up with \(commonHandlers.count) common handlers")
            completion?()
        }
    }

    /// 预热 Configuration
    private func setupWarmConfiguration() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.dataDetectorTypes = []

        // ============================================================
        // OLD APPROACH (DISABLED): Custom bark-cache:// URL Scheme
        // This approach required HTML modification and is no longer used
        // ============================================================
        // let schemeHandler = CacheURLSchemeHandler()
        // config.setURLSchemeHandler(schemeHandler, forURLScheme: "bark-cache")

        // ============================================================
        // MANIFEST CACHE: custom:// URL Scheme with loadHTMLString + baseURL
        // Uses WKURLSchemeHandler to intercept custom:// requests
        // NO HTML modification or JS injection required
        // ============================================================
        // HTML uses relative paths (src="logo.png")
        // baseURL = "custom://" makes relative paths auto-complete to custom://logo.png
        // WKURLSchemeHandler looks up real URL from manifest.json
        ManifestURLSchemeHandler.register(to: config, scheme: "custom")

        // 预注入 Bridge 脚本
        let script = Self.bridgeUserScript
        config.userContentController.addUserScript(script)

        self.preheatedUserScript = script
        self.warmConfiguration = config

        WebBridgeLogger.shared.log(.info, "[OK] [WebBridgePool] Configuration warmed up with System URLCache (no HTML modification needed)")
    }

    // MARK: - 获取和回收

    /// 获取 Bridge 实例
    /// - Returns: 预热的 Bridge 实例或新创建的实例
    public func acquireBridge() -> WebJavaScriptBridge {
        lock.lock()
        let bridge = warmBridge
        warmBridge = nil
        lock.unlock()

        if let bridge = bridge {
            WebBridgeLogger.shared.log(.info, "[RECYCLE] [WebBridgePool] Acquired warm bridge")
            return bridge
        }

        WebBridgeLogger.shared.log(.info, "[NEW] [WebBridgePool] Created new bridge")
        return WebJavaScriptBridge()
    }

    /// 回收 Bridge 实例
    /// - Parameter bridge: 要回收的 Bridge 实例
    public func recycleBridge(_ bridge: WebJavaScriptBridge) {
        bridge.endManagedHTMLAppSession()
        // 宿主对某个页面的担保只属于刚才那个容器；复用的 Bridge 不继承它。
        bridge.isHostOwnedDocument = nil
        lock.lock()
        // 只保留一个预热实例
        if warmBridge == nil {
            warmBridge = bridge
            WebBridgeLogger.shared.log(.info, "[RECYCLE] [WebBridgePool] Recycled bridge")
        } else {
            WebBridgeLogger.shared.log(.warning, "[WARN] [WebBridgePool] Pool full, bridge not recycled")
        }
        lock.unlock()
    }

    /// 获取预热的 Configuration
    /// - Returns: 预热的 Configuration 或新的 Configuration
    public func acquireConfiguration() -> WKWebViewConfiguration {
        lock.lock()
        let config = warmConfiguration
        lock.unlock()

        return config ?? WKWebViewConfiguration()
    }

    // MARK: - 内存管理

    /// 内存警告时清理
    public func didReceiveMemoryWarning() {
        lock.lock()
        warmBridge = nil
        lock.unlock()
        WebBridgeLogger.shared.log(.warning, "[CLEAN] [WebBridgePool] Cleared warm bridge due to memory warning")
    }

    /// 清空所有缓存
    public func clearCache() {
        lock.lock()
        warmBridge = nil
        warmConfiguration = nil
        preheatedUserScript = nil
        lock.unlock()
        WebBridgeLogger.shared.log(.info, "[CLEAN] [WebBridgePool] All cache cleared")
    }

    // MARK: - Helper

    /// The `window.BarkBridge` document-start script for a host-owned page
    /// that builds its own `WKWebViewConfiguration` instead of taking the
    /// pooled one. Without it a page has no `callNative` to call: the lab's
    /// own page defines the object inline, the example pages do not, so on
    /// Drel 180 a lab example opened in a host panel read no bridge.
    public static var bridgeUserScript: WKUserScript {
        WKUserScript(
            source: bridgeScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }

    /// The script text. A `static let` on purpose: `setupWarmConfiguration`
    /// runs inside `shared`'s `init`, so a factory that reached back through
    /// `WebBridgePool.shared` re-entered the `dispatch_once` and the Swift
    /// runtime trapped (SIGTRAP) on every launch of Drel 181 — the app killed
    /// itself three seconds in, before a test host could connect.
    static let bridgeScriptSource: String = """
        window.BarkBridge = {
            callNative: function(action, params) {
                console.log('[SEND] [Bark] callNative:', action, params);
                return new Promise((resolve, reject) => {
                    const id = ++window.BarkBridge._callbackId;
                    window.BarkBridge._callbacks[id] = { resolve, reject };
                    const message = {
                        action: action,
                        params: params || {},
                        callbackId: String(id)
                    };
                    try {
                        window.webkit.messageHandlers.barkBridge.postMessage(message);
                    } catch (error) {
                        console.error('[FAIL] [Bark] Failed:', error);
                        reject(error);
                    }
                });
            },
            _callbackId: 0,
            _callbacks: {},
            receiveResult: function(result) {
                console.log('[RECV] [Bark] Received result:', result);
                const id = result.callbackId;
                let callback = this._callbacks[id];
                if (callback) {
                    if (result.success !== false) {
                        callback.resolve(result);
                    } else {
                        callback.reject(new Error(result.error || 'Unknown error'));
                    }
                    delete this._callbacks[id];
                }
            },
            receiveEvent: function(event, data) {
                console.log('[NOTIF] [Bark] Received event:', event, data);

                // 兼容旧的音频回调
                if (event === 'onAudioLevelChange' || event === 'onAudioLevel') {
                    if (window.onAudioLevel) window.onAudioLevel(data.level !== undefined ? data.level : data);
                    if (window.onAudioLevelChange) window.onAudioLevelChange(data.level !== undefined ? data.level : data);
                }

                // 手势事件回调
                if (event === 'onGesture') {
                    if (window.onGesture) window.onGesture(data);
                    const customEvent = new CustomEvent('bark_gesture', { detail: data });
                    window.dispatchEvent(customEvent);
                }

                // 触发全局 CustomEvent
                const customEvent = new CustomEvent('bark_' + event, { detail: data });
                window.dispatchEvent(customEvent);
            }
        };
        console.log('[OK] [Bark] BarkBridge initialized');
        """
}
