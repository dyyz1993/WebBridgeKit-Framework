//
//  WebBrowserManager.swift
//  WebBridgeKit
//
//  Created by Claude on 2025-01-14.
//  Copyright © 2025年 WebBridgeKit. All rights reserved.
//

import Foundation
import UIKit
import os.log

/// UI tests generate very high log volume; libtrace quarantines the client and
/// a framework fault callback can crash the process mid-query. Keep error-level
/// logging always; drop info-level noise under --UITesting.
private func uiTestQuietLog(_ message: StaticString, type: OSLogType = .info) {
    let isUITesting = ["-UITesting", "--UITesting", "--ui-testing"]
        .contains { ProcessInfo.processInfo.arguments.contains($0) }
    guard !isUITesting || type == .error else { return }
    os_log(message, log: OSLog.default, type: type)
}


// Framework imports

/// 浏览器管理器 - 支持依赖注入
/// 负责管理浏览器页面的打开、关闭和历史记录
public class WebBrowserManager: WebBrowserManaging {

    // MARK: - Singleton

    public static let shared = WebBrowserManager()

    // 允许创建测试实例
    public init() {}

    // MARK: - HTML App Settings Handoff

    /// Host hook presenting the product-side app settings screen when the
    /// browser menu's "应用设置" entry is tapped for a registered HTML app.
    /// The SDK stays product-agnostic; hosts like SuperApp install this hook.
    public var appPermissionSettingsPresenter: ((UIViewController, HTMLAppManifest) -> Void)?
    /// 原生网页授权管理页 presenter（SuperApp 注入 WebOriginGrantsView 容器）
    public var webGrantsPresenter: ((UIViewController) -> Void)?
    /// Host hook for the next immersive web view. Set it before `openBrowser`
    /// and the hook runs before the first navigation can execute JavaScript.
    public var immersiveHostExtensionProvider: (() -> WebBrowserHostExtension?)?

    // MARK: - Navigation History

    /// 导航历史项
    public struct NavigationItem: @unchecked Sendable {
        public let url: URL
        public let title: String?
        public let timestamp: Date
        public let viewController: UIViewController
        public let displayMode: WebBrowserParams.DisplayMode
    }

    /// 状态保护队列（串行队列确保线程安全）
    private let stateQueue = DispatchQueue(label: "com.webbridgekit.stateQueue")

    /// 导航栈
    private var navigationStack: [NavigationItem] = []

    /// 当前索引
    private var _currentIndex: Int = 0

    /// 当前索引的线程安全访问
    public private(set) var currentIndex: Int {
        get { stateQueue.sync { self._currentIndex } }
        set { stateQueue.async(flags: .barrier) { self._currentIndex = newValue } }
    }

    /// 当前活动的浏览器实例（不包括弹窗）
    private var _currentBrowser: UIViewController?

    /// 当前浏览器的线程安全访问
    public var currentBrowser: UIViewController? {
        get { stateQueue.sync { self._currentBrowser } }
        set { stateQueue.async(flags: .barrier) { self._currentBrowser = newValue } }
    }

    /// 当前活动的弹窗实例
    private var _currentModal: ModalWebViewController?

    /// 当前弹窗的线程安全访问
    public var currentModal: ModalWebViewController? {
        get { stateQueue.sync { self._currentModal } }
        set { stateQueue.async(flags: .barrier) { self._currentModal = newValue } }
    }

    // MARK: - Session Restore

    /// iOS 在系统设置修改隐私权限（TCC，如相册/相机）时会终止 App——
    /// 「前往系统设置」引导流程回来必然是冷启动、落在首页。记录最近
    /// 浏览页，冷启动在恢复窗口内自动重开，权限引导闭环不断链。
    private static let lastBrowserURLKey = "com.webbridgekit.browser.lastURL"
    private static let lastBrowserAtKey = "com.webbridgekit.browser.lastAt"
    /// 恢复窗口：太久之前的会话不复活（用户主动关闭页面也会即时清除）
    public static let sessionRestoreWindow: TimeInterval = 300

    func persistLastSession(url: URL) {
        guard !url.isFileURL else {
            clearLastSession()
            return
        }
        UserDefaults.standard.set(url.absoluteString, forKey: Self.lastBrowserURLKey)
        UserDefaults.standard.set(Date(), forKey: Self.lastBrowserAtKey)
    }

    func clearLastSession() {
        UserDefaults.standard.removeObject(forKey: Self.lastBrowserURLKey)
        UserDefaults.standard.removeObject(forKey: Self.lastBrowserAtKey)
    }

    /// UI-test hook: deterministic launches must not inherit the previous
    /// run's restorable browser URL.
    public static func clearLastSessionIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("--clear-last-session") else { return }
        UserDefaults.standard.removeObject(forKey: lastBrowserURLKey)
        UserDefaults.standard.removeObject(forKey: lastBrowserAtKey)
    }

    /// 冷启动时若上次浏览在恢复窗口内，返回其 URL
    public static func restorableLastURL() -> URL? {
        guard let raw = UserDefaults.standard.string(forKey: lastBrowserURLKey),
              let url = URL(string: raw),
              !url.isFileURL,
              let at = UserDefaults.standard.object(forKey: lastBrowserAtKey) as? Date,
              Date().timeIntervalSince(at) <= sessionRestoreWindow else { return nil }
        return url
    }

    // MARK: - Open Browser

    /// 打开浏览器（统一入口，带错误处理）
    /// - Parameters:
    ///   - url: 要加载的 URL
    ///   - params: 浏览器配置参数
    ///   - forceRefresh: 是否强制刷新（绕过缓存）
    ///   - animated: 是否使用动画
    ///   - sourceViewController: 来源 ViewController（可选）
    ///   - completion: 完成回调，返回 Result
    public func openBrowser(
        url: URL,
        params: WebBrowserParams? = nil,
        forceRefresh: Bool = false,
        from sourceViewController: UIViewController? = nil,
        animated: Bool = true,
        completion: ((Result<Void, any Error>) -> Void)? = nil
    ) {
        uiTestQuietLog("=== WebBrowserManager.openBrowser ===")
                
        // Ensure all UI operations happen on main thread
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                os_log("[FAIL] WebBrowserManager 已被释放", log: OSLog.default, type: .error)
                completion?(.failure(WebBridgeError.browserOpenFailed(reason: "WebBrowserManager deallocated")))
                return
            }

            let effectiveParams = params ?? WebBrowserParams.from(url: url)
            persistLastSession(url: url)
            uiTestQuietLog("DisplayMode: %ld")

            switch effectiveParams.displayMode {
            case .modal:
                self.openModalBrowser(url: url, params: effectiveParams, from: sourceViewController, forceRefresh: forceRefresh, animated: animated)
            case .immersive:
                self.openImmersiveBrowser(url: url, params: effectiveParams, from: sourceViewController, forceRefresh: forceRefresh, animated: animated)
            case .normal:
                self.openNormalBrowser(url: url, params: effectiveParams, from: sourceViewController, forceRefresh: forceRefresh, animated: animated)
            }

            completion?(.success(()))
        }
    }

    /// 从通知打开浏览器（供 AppDelegate 调用）
    public func openBrowser(from notification: Notification) {
        guard let pageName = notification.userInfo?["page"] as? String else {
            StructuredLogger.shared.error("[FAIL] [WebBrowserManager] BarkOpenWebPage notification missing page name", category: .bridge)
            return
        }

        StructuredLogger.shared.debug("[MOBILE] [WebBrowserManager] Opening web page: \(pageName)", category: .bridge)

        // 构建内部 URL
        var components = URLComponents(string: "webbridgekit://internal")
        components?.queryItems = [URLQueryItem(name: "page", value: pageName)]

        if let url = components?.url {
            openBrowser(url: url, params: WebBrowserParams.from(url: url), from: getTopViewController())
        }
    }

    // MARK: - Private Open Methods

    @MainActor
    private func openNormalBrowser(
        url: URL,
        params: WebBrowserParams,
        from sourceViewController: UIViewController?,
        forceRefresh: Bool = false,
        animated: Bool = true
    ) {
        uiTestQuietLog("=== openNormalBrowser ===")

        guard let navController = getNavigationController(from: sourceViewController) else {
            os_log("[FAIL] 找不到 NavigationController", log: OSLog.default, type: .error)
            StructuredLogger.shared.error("[FAIL] [WebBrowserManager] No navigation controller found", category: .bridge)

            // 尝试获取顶层的 view controller
            if let topVC = getTopViewController() {
                            }
            return
        }

        uiTestQuietLog("[OK] 找到 NavigationController")

        // Safari-style reuse: when the user is already inside a browser
        // (e.g. testing the push catalog in the in-app browser and tapping
        // a push banner), load the new URL in place instead of stacking a
        // second browser layer the user must close twice to leave.
        if let top = navController.topViewController,
           let existing = top as? WebBrowserViewController {
            uiTestQuietLog("栈顶已是浏览器，原地加载新 URL")
            existing.loadURLDirect(url, forceRefresh: forceRefresh)
            currentBrowser = existing
            return
        }

        let webVC = createWebViewController(for: url, params: params)
        addToNavigationStack(webVC, url: url, params: params)

        navController.pushViewController(webVC, animated: animated)
        currentBrowser = webVC

        // Installed strong-offline packages use the direct local-file path;
        // standard PWAs keep WKWebView's native storage/service-worker behavior.
        if let browserVC = webVC as? WebBrowserViewController {
            uiTestQuietLog("PWA loader selected: %{public}@")
            if self.shouldUseManifestLoader(for: url, params: params) {
                browserVC.loadURLWithCache(url, forceRefresh: forceRefresh)
            } else {
                DispatchQueue.main.async {
                    browserVC.loadURLDirect(url, forceRefresh: forceRefresh)
                }
            }
        } else if let pwaVC = webVC as? WebViewController {
            pwaVC.loadURL(url, preferCachedContent: params.preferCachedContent)
        }

        uiTestQuietLog("[OK] 已推送浏览器到导航栈")
        StructuredLogger.shared.info("[OK] [WebBrowserManager] Pushed normal browser to navigation stack", category: .bridge)
    }

    @MainActor
    private func openImmersiveBrowser(
        url: URL,
        params: WebBrowserParams,
        from sourceViewController: UIViewController?,
        forceRefresh: Bool = false,
        animated: Bool = true
    ) {
        uiTestQuietLog("=== openImmersiveBrowser ===")

        guard let navController = getNavigationController(from: sourceViewController) else {
            os_log("[FAIL] 找不到 NavigationController", log: OSLog.default, type: .error)
            StructuredLogger.shared.error("[FAIL] [WebBrowserManager] No navigation controller found", category: .bridge)
            return
        }

        uiTestQuietLog("[OK] 找到 NavigationController")
        let webVC = createWebViewController(for: url, params: params)
        addToNavigationStack(webVC, url: url, params: params)

        navController.pushViewController(webVC, animated: animated)
        currentBrowser = webVC

        // Installed strong-offline packages use the direct local-file path;
        // standard PWAs keep WKWebView's native storage/service-worker behavior.
        if let browserVC = webVC as? WebBrowserViewController {
            uiTestQuietLog("PWA loader selected: %{public}@")
            if self.shouldUseManifestLoader(for: url, params: params) {
                browserVC.loadURLWithCache(url, forceRefresh: forceRefresh)
            } else {
                DispatchQueue.main.async {
                    browserVC.loadURLDirect(url, forceRefresh: forceRefresh)
                }
            }
        } else if let pwaVC = webVC as? WebViewController {
            pwaVC.loadURL(url, preferCachedContent: params.preferCachedContent)
        }

        uiTestQuietLog("[OK] 已推送沉浸式浏览器到导航栈")
        StructuredLogger.shared.info("[OK] [WebBrowserManager] Pushed immersive browser to navigation stack", category: .bridge)
    }

    private func openModalBrowser(
        url: URL,
        params: WebBrowserParams,
        from sourceViewController: UIViewController?,
        forceRefresh: Bool = false,
        animated: Bool = true
    ) {
        guard let presentingVC = sourceViewController ?? getTopViewController() else {
            StructuredLogger.shared.error("[FAIL] [WebBrowserManager] No view controller to present modal", category: .bridge)
            return
        }

        // Note: Modal mode uses ModalWebViewController which wraps WebViewController.
        // Unlike WebBrowserViewController (used in normal/immersive modes), WebViewController
        // does not support Manifest caching via loadURLWithCache().
        // Modal mode is designed for simple popups/overlays, not full-featured browsing.
        // The forceRefresh parameter is accepted for API consistency but not used in Modal mode.

        // 获取模态配置
        let config = params.toModalConfig()

        // 创建 ModalWebViewController
        let modalVC: ModalWebViewController
        if url.isFileURL {
            let pageName = getPageName(from: url)
            modalVC = ModalWebViewController(htmlName: pageName, config: config)
        } else {
            modalVC = ModalWebViewController(url: url, config: config, browserParams: params)
        }

        modalVC.modalPresentationStyle = .overFullScreen
        modalVC.modalTransitionStyle = .crossDissolve

        currentModal = modalVC
        presentingVC.present(modalVC, animated: animated)

        StructuredLogger.shared.info("[OK] [WebBrowserManager] Presented modal browser (animated: \(animated))", category: .bridge)
    }

    // MARK: - Close Browser

    /// 关闭当前浏览器
    /// - Parameters:
    ///   - animated: 是否使用动画
    ///   - reason: 关闭原因
    public func closeBrowser(animated: Bool = true, reason: WebBrowserParams.CloseReason = .userAction) {
        // Ensure all UI operations happen on main thread
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // 如果有弹窗，先关闭弹窗
            if let modal = self.currentModal {
                self.dismissModal(modal, animated: animated)
                self.currentModal = nil
                return
            }

            // 关闭正常的浏览器页面
            guard let navController = self.getNavigationController(),
                  navController.viewControllers.count > 1 else {
                StructuredLogger.shared.warning("[WARN] [WebBrowserManager] Cannot close - only one page in stack", category: .bridge)
                return
            }

            // 从导航栈弹出
            navController.popViewController(animated: animated)

            // 更新历史栈 - 与实际导航栈同步
            self.stateQueue.async(flags: .barrier) { [weak self] in
                guard let self = self else { return }
                // 根据 navController 的实际状态同步 navigationStack
                let actualCount = navController.viewControllers.count
                if self._currentIndex >= actualCount {
                    // currentIndex 超出实际范围，重新同步
                    self._currentIndex = max(0, actualCount - 1)
                }

                // 从导航栈中移除 - 使用边界检查
                if !self.navigationStack.isEmpty && self._currentIndex < self.navigationStack.count {
                    self.navigationStack.remove(at: self._currentIndex)
                } else if self._currentIndex >= self.navigationStack.count {
                    // navigationStack 不同步，重新构建
                    self._currentIndex = max(0, self.navigationStack.count - 1)
                }
            }

            self.currentBrowser = navController.topViewController

            StructuredLogger.shared.info("[OK] [WebBrowserManager] Closed browser, reason: \(reason)", category: .bridge)
        }
    }

    private func dismissModal(_ modal: UIViewController, animated: Bool) {
        if let presented = modal.presentingViewController {
            presented.dismiss(animated: animated)
        }
    }

    // MARK: - History Management

    /// 获取导航历史
    public func getNavigationHistory() -> [NavigationItem] {
        return stateQueue.sync { navigationStack }
    }

    /// 后退
    /// - Parameter steps: 后退的步数
    /// - Returns: 是否成功
    @discardableResult
    public func goBack(steps: Int = 1) -> Bool {
        // 检查是否在主线程
        if Thread.isMainThread {
            return executeGoBack(steps: steps)
        } else {
            var result = false
            DispatchQueue.main.sync { [weak self] in
                result = self?.executeGoBack(steps: steps) ?? false
            }
            return result
        }
    }

    private func executeGoBack(steps: Int) -> Bool {
        guard let navController = getNavigationController() else {
            StructuredLogger.shared.warning("[WARN] [WebBrowserManager] Cannot go back - no navigation controller", category: .bridge)
            return false
        }

        // 直接使用 UINavigationController 的 viewControllers 数量判断
        let canGoBack = navController.viewControllers.count > 1

        if canGoBack {
            for _ in 0..<steps {
                // 检查是否还能后退
                if navController.viewControllers.count > 1 {
                    navController.popViewController(animated: true)
                } else {
                    break
                }
            }

            // 更新内部索引 - 与实际导航栈同步
            stateQueue.async(flags: .barrier) { [weak self] in
                guard let self = self else { return }
                let actualCount = navController.viewControllers.count
                self._currentBrowser = navController.topViewController
                // 确保 currentIndex 在有效范围内
                self._currentIndex = max(0, min(actualCount - 1, self.navigationStack.count))
            }

            StructuredLogger.shared.info("[OK] [WebBrowserManager] Went back \(steps) steps", category: .bridge)
            return true
        } else {
            StructuredLogger.shared.warning("[WARN] [WebBrowserManager] Cannot go back - at beginning of stack", category: .bridge)
            return false
        }
    }

    /// 前进
    /// - Parameter steps: 前进的步数
    /// - Returns: 是否成功
    @discardableResult
    public func goForward(steps: Int = 1) -> Bool {
        // 检查是否在主线程
        if Thread.isMainThread {
            return executeGoForward(steps: steps)
        } else {
            var result = false
            DispatchQueue.main.sync { [weak self] in
                result = self?.executeGoForward(steps: steps) ?? false
            }
            return result
        }
    }

    private func executeGoForward(steps: Int) -> Bool {
        let (targetIndex, item) = stateQueue.sync { () -> (Int, NavigationItem?) in
            let targetIndex = _currentIndex + steps
            guard targetIndex < navigationStack.count else {
                return (targetIndex, nil)
            }
            return (targetIndex, navigationStack[targetIndex])
        }

        guard let item = item else {
            StructuredLogger.shared.warning("[WARN] [WebBrowserManager] Cannot go forward - at end of stack", category: .bridge)
            return false
        }

        guard let navController = getNavigationController() else {
            StructuredLogger.shared.warning("[WARN] [WebBrowserManager] Cannot go forward - no navigation controller", category: .bridge)
            return false
        }

        navController.pushViewController(item.viewController, animated: true)

        // 更新状态
        stateQueue.async(flags: .barrier) { [weak self] in
            self?._currentIndex = targetIndex
            self?._currentBrowser = item.viewController
        }

        StructuredLogger.shared.info("[OK] [WebBrowserManager] Went forward \(steps) steps", category: .bridge)
        return true
    }

    // MARK: - Current State

    /// 获取当前浏览器实例
    public func getCurrentBrowser() -> UIViewController? {
        return stateQueue.sync { _currentModal ?? _currentBrowser }
    }

    // MARK: - Helper Methods

    @MainActor
    private func createWebViewController(for url: URL, params: WebBrowserParams) -> UIViewController {
        StructuredLogger.shared.debug("[TOOL] [WebBrowserManager] createWebViewController called for URL: \(url.absoluteString)", category: .bridge)
        StructuredLogger.shared.debug("[TOOL] [WebBrowserManager] params.hideTabBar: \(params.hideTabBar)", category: .bridge)
        StructuredLogger.shared.debug("[TOOL] [WebBrowserManager] params.displayMode: \(params.displayMode)", category: .bridge)

        // A verified strong-offline package is already a complete local
        // document tree. Sending its file URL through the legacy manifest
        // loader makes that loader try to rediscover/download metadata and can
        // leave the WebView blank when the device is offline. Local packages
        // must always use WKWebView's file loader instead.
        if !shouldUseManifestLoader(for: url, params: params) {
            let pwaVC = WebViewController()
            pwaVC.hostExtension = immersiveHostExtensionProvider?()
            _ = pwaVC.view
            pwaVC.configure(with: params)
            pwaVC.title = params.customTitle ?? ((url.host == "localhost") ? nil : url.host)
            pwaVC.hidesBottomBarWhenPushed = params.hideTabBar
            pwaVC.view.accessibilityIdentifier = "browserManager.container"
            pwaVC.webView.accessibilityIdentifier = "browserManager.webView"
            immersiveHostExtensionProvider = nil
            Task {
                try? await WebPageHistoryManager.shared.addOrUpdateHistory(url: url, title: pwaVC.title)
            }
            StructuredLogger.shared.info("[OK] [WebBrowserManager] Standard PWA container created", category: .bridge)
            return pwaVC
        }

        //  关键：必须在创建时就设置 hidesBottomBarWhenPushed（在 push 之前）
        // 使用 WebBrowserViewController 以支持页面自动缓存功能
        let webVC: WebBrowserViewController
        if isLocalURL(url) {
            // 对于本地URL，需要特殊处理
            let pageName = getPageName(from: url)
            StructuredLogger.shared.debug("[TOOL] [WebBrowserManager] Creating WebBrowserViewController for local URL: \(pageName)", category: .bridge)
            webVC = WebBrowserViewController(url: url, hostExtension: immersiveHostExtensionProvider?())
            webVC.title = params.customTitle ?? pageName
        } else {
            StructuredLogger.shared.debug("[TOOL] [WebBrowserManager] Creating WebBrowserViewController for remote URL", category: .bridge)
            webVC = WebBrowserViewController(url: url, hostExtension: immersiveHostExtensionProvider?())

            //  优化：如果是 localhost，不作为标题显示
            let displayTitle = (url.host == "localhost") ? nil : url.host
            webVC.title = params.customTitle ?? displayTitle

            //  添加到历史记录追踪（只追踪外部URL）
            Task {
                try? await WebPageHistoryManager.shared.addOrUpdateHistory(url: url, title: webVC.title)
            }
            StructuredLogger.shared.debug("[NOTE] [WebBrowserManager] Added to history: \(url.absoluteString)", category: .bridge)
        }

        //  必须在 push 之前设置 hidesBottomBarWhenPushed
        webVC.hidesBottomBarWhenPushed = params.hideTabBar
        webVC.configure(with: params)
        immersiveHostExtensionProvider = nil

        // 添加 accessibility identifier
        webVC.view.accessibilityIdentifier = "browserManager.container"

        StructuredLogger.shared.info("[OK] [WebBrowserManager] WebBrowserViewController created successfully", category: .bridge)

        return webVC
    }

    private func addToNavigationStack(_ viewController: UIViewController, url: URL, params: WebBrowserParams) {
        let item = NavigationItem(
            url: url,
            title: viewController.title,
            timestamp: Date(),
            viewController: viewController,
            displayMode: params.displayMode
        )

        // 如果当前不在栈顶，移除后面的项
        stateQueue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }
            if self._currentIndex < self.navigationStack.count - 1 {
                self.navigationStack = Array(self.navigationStack.prefix(self._currentIndex + 1))
            }

            self.navigationStack.append(item)
            self._currentIndex = self.navigationStack.count - 1
        }
    }

    private func isLocalURL(_ url: URL) -> Bool {
        return url.scheme == "bark" || url.pathExtension == "html"
    }

    func shouldUseManifestLoader(for url: URL, params: WebBrowserParams) -> Bool {
        params.useManifestLoader && !url.isFileURL
    }

    private func getPageName(from url: URL) -> String {
        if url.scheme == "bark", let page = getValueFromQuery(url: url, key: "page") {
            return page
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private func getValueFromQuery(url: URL, key: String) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            return nil
        }
        return queryItems.first(where: { $0.name == key })?.value
    }

    // MARK: - Navigation Controller Helpers

    private func getNavigationController(from sourceViewController: UIViewController? = nil) -> UINavigationController? {
        if let source = sourceViewController {
            return findNavigationController(from: source)
        }
        return findNavigationController(from: getTopViewController())
    }

    private func findNavigationController(from viewController: UIViewController?) -> UINavigationController? {
        guard let viewController = viewController else { return nil }

        //  修复：先向上查找 parent 链（这是关键的修复）
        var current: UIViewController? = viewController
        while let parent = current?.parent {
            if let navController = parent as? UINavigationController {
                uiTestQuietLog("[OK] 通过 parent 找到 NavigationController")
                return navController
            }
            current = parent
        }

        // Direct navigation controller
        if let navController = viewController as? UINavigationController {
            return navController
        }

        // Tab bar controller - check selected view controller
        if let tabBarController = viewController as? UITabBarController,
           let selected = tabBarController.selectedViewController {
            return findNavigationController(from: selected)
        }

        // Split view controller - check detail view controller
        if #available(iOS 14.0, *),
           let splitViewController = viewController as? UISplitViewController {
            // For iPad, the detail view controller is usually what we want
            if let detail = splitViewController.viewControllers.last {
                return findNavigationController(from: detail)
            }
        }

        // Check presented view controller
        if let presented = viewController.presentedViewController {
            return findNavigationController(from: presented)
        }

        // Check child view controllers
        for child in viewController.children {
            if let nav = findNavigationController(from: child) {
                return nav
            }
        }

        os_log("[FAIL] findNavigationController 未找到 NavigationController", log: OSLog.default, type: .error)
        return nil
    }

    private func getTopViewController() -> UIViewController? {
        // Get the first available window with rootViewController
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.rootViewController != nil {
                return findTopViewController(from: window.rootViewController!)
            }
        }
        return nil
    }

    private func findTopViewController(from viewController: UIViewController) -> UIViewController {
        var topController = viewController
        while let presented = topController.presentedViewController {
            topController = presented
        }
        return topController
    }

}

// MARK: - WebViewController Extensions
// Note: configure(with:) is now defined in WebViewController.swift
