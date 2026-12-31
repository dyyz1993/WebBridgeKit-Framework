//
//  WebJavaScriptBridge.swift
//  WebBridgeKit
//
//  Created by Claude on 2025-01-13.
//  Copyright © 2025年 WebBridgeKit. All rights reserved.
//

import Foundation
import WebKit
import UIKit

/// JS-OC 通信桥接核心类
public class WebJavaScriptBridge: NSObject, WKScriptMessageHandler {

    // MARK: - Properties

    public var nativeHandlers: [String: WebNativeAPI] = [:]  // 改为 public，供 WebTestViewController 访问
    private var handlerFactories: [String: () -> WebNativeAPI] = [:]  // Handler 工厂方法，用于懒加载
    private weak var webView: WKWebView?
    private var userGestureRecognizer: WBKUserGestureRecognizer?
    var userGestureValidationOverride: (() -> Bool)?
    /// Host vouching for a page the host ships itself and loads over HTTPS
    /// (for example an in-app SDK lab). Such a page has no gateway-registered
    /// signed manifest. When this returns `true` for the *current* document,
    /// the declaration gate is satisfied by the host instead, and a
    /// grant-based action no longer shows the consent panel or writes the
    /// permission ledger: the host vouches for the page, so the panel would
    /// only be the host asking the user about the host. The gesture gate, the
    /// host action allowlist and the iOS system permission (a capability the
    /// user denied in Settings still stops with the settings prompt) stay
    /// exactly as they are. `nil` keeps the default behavior.
    public var isHostOwnedDocument: ((URL) -> Bool)?
    private(set) var managedAppID: String?
    private var managedDocumentURL: URL?
    private(set) var managedLaunchPageURL: URL?
    let offlinePackageLocator: HTMLAppOfflinePackageLocator
    public weak var permissionConsentPresenter: HTMLAppPermissionConsentPresenting?
    let trustRegistry: HTMLAppTrustRegistry
    private let permissionLedger: HTMLAppPermissionLedger
    private let nativeAuthorizationProvider: HTMLAppNativeAuthorizationProviding
    let offlineFallbackSignatureVerifier: ((HTMLAppManifest) -> Bool)?, isOfflineProvider: (() -> Bool)?
    private let permissions: BridgeAuthorization
    private var permissionRevocationObserver: NSObjectProtocol?
    private var audioBackgroundObserver: NSObjectProtocol?
    public var currentCallbackId: String?  // 改为 public，供 WebTestViewController 访问
    private let handlersLock = NSLock()  // 线程安全锁
    private let audioSessionLock = NSLock()
    private var audioSessionGeneration = 0

    private func audioGeneration(invalidate: Bool = false) -> Int {
        audioSessionLock.lock()
        defer { audioSessionLock.unlock() }
        if invalidate { audioSessionGeneration += 1 }
        return audioSessionGeneration
    }

    private func stopAudioForSessionEnd() {
        _ = audioGeneration(invalidate: true)
        cancelManagedGatewayRequests()
        handlersLock.lock()
        let audio = nativeHandlers["audioLevel"] as? HTMLAppCapabilityRevocationHandling
        handlersLock.unlock()
        audio?.htmlAppCapabilityDidRevoke()
    }

    private func cancelManagedGatewayRequests() {
        guard let appID = managedAppID,
              let url = effectiveManagedDocumentURL(webView?.url ?? managedDocumentURL),
              let origin = HTMLAppOrigin.canonicalOrigin(forDocumentURL: url),
              let subject = permissions.permissionSubject(appID: appID, origin: origin) else { return }
        permissions.cancelPendingRequests(subject: subject)
    }

    private let history = BridgeCommandHistory()

    // MARK: - Initialization

    public override convenience init() {
        self.init(
            trustRegistry: HTMLAppRuntimeCenter.shared.trustRegistry,
            permissionLedger: HTMLAppRuntimeCenter.shared.permissionLedger,
            nativeAuthorizationProvider: HTMLAppRuntimeCenter.shared.systemPermissionAdapter,
            gatewayIdentity: nil,
            offlineFallbackSignatureVerifier: HTMLAppOfflineFallbackRuntime.signatureVerifier,
            isOfflineProvider: HTMLAppOfflineFallbackRuntime.isOfflineProvider
        )
    }

    public init(
        trustRegistry: HTMLAppTrustRegistry,
        permissionLedger: HTMLAppPermissionLedger,
        nativeAuthorizationProvider: HTMLAppNativeAuthorizationProviding,
        gatewayIdentity: String? = "test-gateway",
        offlinePackageLocator: HTMLAppOfflinePackageLocator = HTMLAppOfflinePackageLocator(),
        offlineFallbackSignatureVerifier: ((HTMLAppManifest) -> Bool)? = nil, isOfflineProvider: (() -> Bool)? = nil
    ) {
        self.trustRegistry = trustRegistry
        self.permissionLedger = permissionLedger
        self.nativeAuthorizationProvider = nativeAuthorizationProvider
        self.offlinePackageLocator = offlinePackageLocator
        self.offlineFallbackSignatureVerifier = offlineFallbackSignatureVerifier; self.isOfflineProvider = isOfflineProvider
        let gateway = HTMLAppCapabilityGateway(
            trustRegistry: trustRegistry,
            permissionLedger: permissionLedger,
            nativeAuthorizationProvider: nativeAuthorizationProvider
        )
        permissions = BridgeAuthorization(capabilityGateway: gateway, gatewayIdentity: gatewayIdentity)
        super.init()
        permissionConsentPresenter = HTMLAppPermissionPromptPresenter.shared
        permissionRevocationObserver = NotificationCenter.default.addObserver(
            forName: .htmlAppPermissionDidRevoke,
            object: permissionLedger,
            queue: nil
        ) { [weak self] notification in
            self?.handlePermissionRevocation(notification)
        }
        audioBackgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.stopAudioForSessionEnd() }
        handlerFactories = BridgeHandlerFactories.make()
    }

    deinit {
        endManagedHTMLAppSession()
        if let permissionRevocationObserver {
            NotificationCenter.default.removeObserver(permissionRevocationObserver)
        }
        if let audioBackgroundObserver { NotificationCenter.default.removeObserver(audioBackgroundObserver) }
    }

    // MARK: - WKScriptMessageHandler

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else {
            WebBridgeLogger.shared.error("Invalid message format")
            sendErrorToJS("Invalid message format", callbackId: nil)
            return
        }
        handle(body: body) { [weak self] result, callbackID in
            self?.sendResultToJS(result, callbackId: callbackID)
        }
    }

    /// 页面 meta 声明身份（didFinish 时由宿主通过 extractionScript 读取回填）。
    /// nil = 页面未声明，维持 origin 身份（完全向后兼容）。
    private(set) var declaredIdentity: HTMLAppDeclaredIdentity?

    /// 宿主在导航完成后调用：读取页面 meta 声明并应用到判定链。
    public func updateDeclaredIdentity(from extractionResult: Any?) {
        declaredIdentity = HTMLAppDeclaredIdentity.parse(extractionResult: extractionResult)
        WBKGateTrace.log("declaredIdentity=\(self.declaredIdentity?.namespacedAppID ?? "nil")")
    }

    public func refreshDeclaredIdentity() {
        guard let webView else { return }
        webView.evaluateJavaScript(HTMLAppDeclaredIdentity.extractionScript) { [weak self] result, _ in
            self?.updateDeclaredIdentity(from: result)
        }
    }

    public func configureManagedHTMLApp(appID: String?, documentURL: URL?) {
        let previousAppID = managedAppID
        let previousURL = managedDocumentURL
        let previousOrigin = previousURL.flatMap(HTMLAppOrigin.canonicalOrigin(forDocumentURL:))
        let nextOrigin = documentURL.flatMap(HTMLAppOrigin.canonicalOrigin(forDocumentURL:))
        if previousAppID != appID || previousOrigin != nextOrigin {
            if let previousAppID {
                endManagedHTMLAppSession(appID: previousAppID, documentURL: previousURL)
            } else {
                permissions.cancelPendingAuthorizations()
            }
        }
        managedAppID = appID
        managedDocumentURL = documentURL
        managedLaunchPageURL = documentURL
        updateHandlerScopes(appID: appID)
    }

    /// Handlers that keep per-session state learn which app now owns them.
    private func updateHandlerScopes(appID: String?) {
        handlersLock.lock()
        let scoped = nativeHandlers.values.compactMap { $0 as? HTMLAppSessionScopedHandling }
        handlersLock.unlock()
        scoped.forEach { $0.htmlAppSessionDidChange(appID: appID) }
    }

    private func notifySessionScopedHandlers(appID: String?) {
        handlersLock.lock()
        let scoped = nativeHandlers.values.compactMap { $0 as? HTMLAppSessionScopedHandling }
        handlersLock.unlock()
        scoped.forEach { $0.htmlAppSessionDidEnd(appID: appID) }
    }

    public func updateManagedHTMLAppDocumentURL(_ documentURL: URL?) {
        let launchPageURL = managedLaunchPageURL
        configureManagedHTMLApp(appID: managedAppID, documentURL: documentURL)
        managedLaunchPageURL = launchPageURL
    }

    public func endManagedHTMLAppSession() {
        endManagedHTMLAppSession(appID: managedAppID, documentURL: managedDocumentURL ?? webView?.url)
        managedAppID = nil
        managedDocumentURL = nil
        managedLaunchPageURL = nil
    }

    private func endManagedHTMLAppSession(appID: String?, documentURL: URL?) {
        stopAudioForSessionEnd()
        notifySessionScopedHandlers(appID: appID)
        permissions.cancelPendingAuthorizations()
        guard let appID else { return }
        guard let documentURL = effectiveManagedDocumentURL(documentURL),
              let origin = HTMLAppOrigin.canonicalOrigin(forDocumentURL: documentURL) else { return }
        guard let subject = permissions.permissionSubject(appID: appID, origin: origin) else { return }
        permissionLedger.revokeSessionGrants(subject: subject)
    }

    private func handlePermissionRevocation(_ notification: Notification) {
        guard let revocation = notification.userInfo?[HTMLAppPermissionRevocationNotification.payloadKey]
                as? HTMLAppPermissionRevocation,
              revocation.appID == managedAppID else {
            return
        }
        let documentURL = effectiveManagedDocumentURL(webView?.url ?? managedDocumentURL)
        guard let documentURL,
              HTMLAppOrigin.canonicalOrigin(forDocumentURL: documentURL) == revocation.origin else {
            return
        }

        if revocation.capability == .microphone {
            _ = audioGeneration(invalidate: true)
            cancelManagedGatewayRequests()
        }

        handlersLock.lock()
        let handlers = nativeHandlers.compactMap { action, handler -> HTMLAppCapabilityRevocationHandling? in
            guard HTMLAppBridgeCapabilityPolicy.affectedCapabilities(for: action).contains(revocation.capability) else {
                return nil
            }
            return handler as? HTMLAppCapabilityRevocationHandling
        }
        handlersLock.unlock()

        DispatchQueue.main.async {
            handlers.forEach { $0.htmlAppCapabilityDidRevoke() }
        }
    }

    /// Shared dispatch path for WKScriptMessageHandler and host containers that
    /// proxy script messages through their own navigation controller.
    public func handle(
        body: [String: Any],
        completion: @escaping (_ result: Any, _ callbackID: String?) -> Void
    ) {
        guard let action = body["action"] as? String else {
            completion(WebBridgeResponse.error(code: 400, message: "Invalid message format"), nil)
            return
        }

        //  Security: Validate command against allowlist
        guard Self.ALLOWED_COMMANDS.contains(action) else {
            let error = "Command not allowed: \(action)"
            Log.error(error, category: .general)
            WebBridgeLogger.shared.log(.error, "[JS Bridge] \(error)")
            StructuredLogger.shared.error("[FAIL] [JS Bridge] Blocked unknown command: \(action)", category: .bridge)

            // 添加到历史记录（标记为失败）
            let callbackId = body["callbackId"] as? String ?? body["messageId"] as? String
            let trace = CommandTraceEntry(
                action: action,
                input: body,
                timestamp: Date(),
                callbackId: callbackId,
                status: .failed
            )
            history.append(trace)

            completion(WebBridgeResponse.error(code: 403, message: error), callbackId)
            return
        }

        if let allowedActions = WebBridgeHostCapabilityPolicy.nativeActionAllowlist,
           !allowedActions.contains(action) {
            completion(WebBridgeResponse.error(code: 403, message: "Action is not enabled by the host policy"),
                       body["callbackId"] as? String ?? body["messageId"] as? String)
            return
        }

        // 获取 callbackId，避免并发时被覆盖。旧版 WebBridge.js 使用 messageId，
        // 这里保留兼容，避免真实 WKWebView Promise 回调无法 resolve。
        let callbackId = body["callbackId"] as? String ?? body["messageId"] as? String
        WBKGateTrace.log("handle action=\(action) cb=\(callbackId ?? "-") self=\(ObjectIdentifier(self))")

        // Read-only: no authorization flow, gesture consumption or permission UI.
        if action == "getCapabilities" {
            completion(WebBridgeResponse.success(data: capabilitySnapshot()).toDictionary(), callbackId)
            return
        }

        // 创建命令跟踪条目
        let trace = CommandTraceEntry(
            action: action,
            input: body,
            timestamp: Date(),
            callbackId: callbackId,
            status: .received
        )

        // 添加到历史记录
        history.append(trace)

        guard let handler = getHandler(for: action) else {
            WebBridgeLogger.shared.error("Unsupported action: \(action)")
            completion(WebBridgeResponse.error(code: 404, message: "Unsupported action: \(action)"), callbackId)

            // 更新跟踪状态为失败
            history.update(action: action, status: .failed, error: "Unsupported action")

            return
        }

        let params = body["params"] as? [String: Any] ?? body
        // Stopping capture or cancelling a pick must never require a new
        // gesture or prompt: it only tears down work the user already started.
        let isAudioStop = action == "audioLevel" && params["action"] as? String == "stop"
        let isPickCancel = action == WebMediaPickerHandler.action && params["action"] as? String == "cancel"
        let isCancellationAction = isAudioStop || isPickCancel
        let audioGenerationAtRequest = audioGeneration(invalidate: isAudioStop)
        if isCancellationAction { cancelManagedGatewayRequests() }
        let authorize: (@escaping (BridgeAuthorization.Decision) -> Void) -> Void = { done in
            if isCancellationAction {
                done(.allowed)
            } else {
                let context = BridgeAuthorization.Context(
                    bridge: self,
                    webViewURL: { self.webView?.url },
                    managedDocumentURL: self.managedDocumentURL,
                    consumeUserGesture: {
                        self.userGestureValidationOverride?() ??
                            (UIApplication.shared.applicationState == .active &&
                                self.userGestureRecognizer?.consumeRecentUserGesture() == true)
                    }
                )
                self.permissions.authorizeIfNeeded(context: context, action: action, body: body, completion: done)
            }
        }
        authorize { [weak self] authorization in
            guard let self else {
                completion(BridgeAuthorization.authorizationError(
                    capability: HTMLAppBridgeCapabilityPolicy.capability(for: action, body: body) ?? .deviceControl,
                    status: .denied,
                    message: "PWA 容器已关闭"
                ), callbackId)
                return
            }
            BridgePermissionSettings.presentIfNeeded(authorization)
            switch authorization {
            case .allowed:
                self.history.update(action: action, status: .executing)
                let queue = action == "audioLevel" ? DispatchQueue.main : DispatchQueue.global(qos: .userInitiated)
                queue.async {
                    if action == "audioLevel", !isAudioStop,
                       self.audioGeneration() != audioGenerationAtRequest {
                        completion(BridgeAuthorization.authorizationError(capability: .microphone, status: .denied,
                                                           message: "麦克风请求已取消"), callbackId)
                        return
                    }
                    handler.handle(body: body) { [weak self] result in
                        self?.history.update(action: action, status: .succeeded, result: result)
                        completion(result, callbackId)
                    }
                }
            case .denied(let result):
                self.history.update(action: action, status: .failed, error: result["error"] as? String)
                completion(result, callbackId)
            }
        }
    }

    /// Reports only the current document's signed declarations and grants.
    /// This is a snapshot, not a promise that a later action will succeed.
    private func capabilitySnapshot() -> [String: Any] {
        let documentURL = effectiveManagedDocumentURL(webView?.url ?? managedDocumentURL)
        let origin = documentURL.flatMap { HTMLAppOrigin.canonicalOrigin(forDocumentURL: $0) }
        let manifest = managedAppID.flatMap { trustRegistry.manifest(for: $0) }
        let subject = managedAppID.flatMap { id in origin.flatMap { permissions.permissionSubject(appID: id, origin: $0) } }
        let pageAllowed = documentURL.map { manifest?.allows(documentURL: $0) == true } ?? false
        // A host-owned document has no manifest; the host vouches for it and
        // its grant-based actions run without a consent panel. Report that as
        // declared + granted so the snapshot matches what a call will do.
        let vouchedByHost = documentURL.map { isHostOwnedDocument?($0) ?? false } ?? false
        return BridgeCapabilitySnapshot(
            manifest: manifest, origin: origin, subject: subject,
            pageAllowed: pageAllowed, vouchedByHost: vouchedByHost,
            nativeAuthorizationProvider: nativeAuthorizationProvider,
            permissionLedger: permissionLedger
        ).dictionary()
    }

    // MARK: - Get Handler (Lazy Loading)

    /// 获取 Handler 实例（懒加载）
    /// 如果实例已存在，直接返回；否则通过工厂方法创建
    /// - Parameter action: Handler 对应的 action 名称
    /// - Returns: Handler 实例，如果不存在则返回 nil
    public func getHandler(for action: String) -> WebNativeAPI? {
        handlersLock.lock()
        defer { handlersLock.unlock() }

        // 如果已创建，直接返回
        if let handler = nativeHandlers[action] {
            return handler
        }

        // 如果未创建，通过工厂方法创建
        guard let factory = handlerFactories[action] else {
            return nil
        }

        // 创建 Handler 实例
        let handler = factory()
        nativeHandlers[action] = handler

        // 设置 WebView 引用
        if let baseHandler = handler as? BaseWebNativeHandler, let webView {
            baseHandler.webView = webView
        }

        StructuredLogger.shared.debug("[RECYCLE] [JS Bridge] 懒加载创建 Handler: \(action)", category: .handler)
        return handler
    }

    private var output: BridgeJavaScriptOutput {
        BridgeJavaScriptOutput { [weak self] in self?.webView }
    }

    public func sendResultToJS(_ result: Any, callbackId: String?) {
        output.sendResultToJS(result, callbackId: callbackId)
    }

    public func sendErrorToJS(_ error: String, callbackId: String?) {
        let result: [String: Any] = ["success": false, "error": error]
        sendResultToJS(result, callbackId: callbackId)
    }

    public func sendEventToJS(event: String, data: Any) {
        output.sendEventToJS(event: event, data: data)
    }

    // MARK: - Set WebView

    public func setWebView(_ webView: WKWebView) {
        self.webView = webView
        if let userGestureRecognizer {
            webView.removeGestureRecognizer(userGestureRecognizer)
        }
        let gestureRecognizer = WBKUserGestureRecognizer()
        gestureRecognizer.cancelsTouchesInView = false
        gestureRecognizer.delaysTouchesBegan = false
        gestureRecognizer.delaysTouchesEnded = false
        webView.addGestureRecognizer(gestureRecognizer)
        userGestureRecognizer = gestureRecognizer
        // 为已创建的 Handler 设置 webView（懒加载模式下，Handler 在 getHandler 时自动设置）
        handlersLock.lock()
        let createdHandlers = Array(nativeHandlers.values)
        handlersLock.unlock()

        for handler in createdHandlers {
            if let baseHandler = handler as? BaseWebNativeHandler {
                baseHandler.webView = webView
            }
        }

        StructuredLogger.shared.debug("[LINK] [JS Bridge] WebView 已设置，已创建 \(createdHandlers.count) 个 Handler", category: .handler)
    }

    // MARK: - Command Trace History Management

    /// 获取最近的命令历史记录
    /// - Parameter limit: 最大返回数量（默认 20）
    /// - Returns: 命令跟踪条目数组
    public func getCommandHistory(limit: Int = 20) -> [CommandTraceEntry] {
        history.recent(limit: limit)
    }

    /// 清空命令历史记录
    public func clearCommandHistory() {
        history.clear()
    }

    /// 按操作名称筛选命令历史
    /// - Parameter action: 操作名称
    /// - Returns: 匹配的命令历史记录
    public func getCommandsByAction(_ action: String) -> [CommandTraceEntry] {
        history.entries(for: action)
    }
}
