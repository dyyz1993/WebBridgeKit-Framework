//
//  WebBrowserViewModel.swift
//  WebBridgeKit
//
//  Created on 2026-01-16.
//

import Foundation
import RxCocoa
import RxSwift
import UIKit
import WebKit

private class WebBrowserBundleFinder {}

/// 浏览器 ViewModel
public class WebBrowserViewModel: ViewModel {

    // MARK: - Input & Output

    public struct Input {
        let loadURL: Driver<URL>
        let goBack: Driver<Void>
        let goForward: Driver<Void>
        let reload: Driver<Void>
        let stopLoading: Driver<Void>
        let bookmarkToggle: Driver<Void>
        let menuTap: Driver<Void>
    }

    public struct Output {
        let title: Driver<String?>
        let url: Driver<URL?>
        let canGoBack: Driver<Bool>
        let canGoForward: Driver<Bool>
        let isLoading: Driver<Bool>
        let estimatedProgress: Driver<Double>
        let showMenu: Driver<Void>
        let error: Driver<String>
    }

    // MARK: - Properties

    private let webView: WKWebView
    private let jsBridge: WebJavaScriptBridge

    /// Host-owned extension installed before the WebView can load a document.
    private let hostExtension: WebBrowserHostExtension?

    /// 桥接实例（宿主 VC 需要在导航完成后回填页面 meta 声明身份）
    public var bridge: WebJavaScriptBridge { jsBridge }
    public let initialURL: URL?
    public private(set) var managedHTMLAppID: String?
    public private(set) var managedHTMLAppDocumentURL: URL?
    public private(set) var offlinePackageFallbackDocumentURL: URL?
    public private(set) var isRecoveringFromOfflinePackageFallback = false
    public let disposeBag = DisposeBag()

    // MARK: - Relay

    private let titleRelay = BehaviorRelay<String?>(value: nil)
    private let urlRelay = BehaviorRelay<URL?>(value: nil)
    private let isLoadingRelay = BehaviorRelay<Bool>(value: false)
    private let showMenuRelay = PublishRelay<Void>()
    private let errorRelay = PublishRelay<String>()

    // MARK: - Initialization

    public init(url: URL? = nil, hostExtension: WebBrowserHostExtension? = nil) {
        self.initialURL = url
        self.hostExtension = hostExtension

        // 创建 WebView 配置和 Bridge
        let (configuration, bridge) = WKWebViewConfiguration.createDefault()
        self.jsBridge = bridge

        #if DEBUG
        // Fixture-driven E2E parity with WebViewController: the immersive
        // PWA browser is a second WebView creation path and must honor the
        // same test-only bootstrap script, or offline-fixture pages silently
        // fall through to the real network.
        if let debugBootstrapScript = HTMLAppOfflineFallbackRuntime.debugBootstrapUserScript,
           !debugBootstrapScript.isEmpty {
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: debugBootstrapScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }
        #endif

        self.webView = WKWebView(frame: .zero, configuration: configuration)
        self.webView.allowsBackForwardNavigationGestures = true

        super.init()

        // 设置 bridge 的 webView
        self.jsBridge.setWebView(self.webView)

        hostExtension?.install(on: self.webView, bridge: self.jsBridge)

        // 设置初始 URL
        if let url = url {
            self.urlRelay.accept(url)
        }
    }

    // MARK: - Transform

    public func transform(input: Input) -> Output {

        // MARK: - 导航事件绑定

        // 标题更新
        webView.rx.title
            .bind(to: titleRelay)
            .disposed(by: disposeBag)

        // URL 变化
        webView.rx.url
            .bind(to: urlRelay)
            .disposed(by: disposeBag)

        // 加载状态
        webView.rx.didStart
            .subscribe(onNext: { [weak self] _ in
                self?.isLoadingRelay.accept(true)
            })
            .disposed(by: disposeBag)

        webView.rx.didFinish
            .subscribe(onNext: { [weak self] _ in
                self?.isLoadingRelay.accept(false)
            })
            .disposed(by: disposeBag)

        webView.rx.didFail
            .subscribe(onNext: { [weak self] (_, error) in
                self?.isLoadingRelay.accept(false)
                self?.errorRelay.accept(error.localizedDescription)
            })
            .disposed(by: disposeBag)

        // MARK: - 用户操作

        // 加载 URL
        input.loadURL
            .drive(onNext: { [weak self] url in
                self?.loadURL(url)
            })
            .disposed(by: disposeBag)

        // 后退
        input.goBack
            .drive(onNext: { [weak self] in
                self?.webView.goBack()
            })
            .disposed(by: disposeBag)

        // 前进
        input.goForward
            .drive(onNext: { [weak self] in
                self?.webView.goForward()
            })
            .disposed(by: disposeBag)

        // 刷新
        input.reload
            .drive(onNext: { [weak self] in
                self?.webView.reload()
            })
            .disposed(by: disposeBag)

        // 停止加载
        input.stopLoading
            .drive(onNext: { [weak self] in
                self?.webView.stopLoading()
            })
            .disposed(by: disposeBag)

        // 菜单
        input.menuTap
            .drive(onNext: { [weak self] in
                self?.showMenuRelay.accept(())
            })
            .disposed(by: disposeBag)

        // MARK: - Output

        return Output(
            title: titleRelay.asDriver(onErrorJustReturn: nil),
            url: urlRelay.asDriver(onErrorJustReturn: nil),
            canGoBack: webView.rx.canGoBack.asDriver(onErrorJustReturn: false),
            canGoForward: webView.rx.canGoForward.asDriver(onErrorJustReturn: false),
            isLoading: isLoadingRelay.asDriver(onErrorJustReturn: false),
            estimatedProgress: webView.rx.estimatedProgress.asDriver(onErrorJustReturn: 0),
            showMenu: showMenuRelay.asDriver(onErrorJustReturn: ()),
            error: errorRelay.asDriver(onErrorJustReturn: "")
        )
    }

    // MARK: - Private Methods

    private func loadURL(_ url: URL) {
        webView.load(URLRequest(url: url))
    }

    // MARK: - Public Methods

    /// 获取 WebView（用于 ViewController）
    public func getWebView() -> WKWebView {
        return webView
    }

    public func configureManagedHTMLApp(appID: String?, documentURL: URL?) {
        managedHTMLAppID = appID
        managedHTMLAppDocumentURL = documentURL
        offlinePackageFallbackDocumentURL = documentURL
        isRecoveringFromOfflinePackageFallback = false
        jsBridge.configureManagedHTMLApp(appID: appID, documentURL: documentURL)
    }

    /// Store builds disable the native bridge, but strong-offline packages still
    /// need the trusted HTTPS page for a bounded recovery. Preserve this URL
    /// separately from the document URL that changes after local navigation.
    public func configureOfflinePackageFallbackContext(appID: String?, documentURL: URL?) {
        managedHTMLAppID = appID
        offlinePackageFallbackDocumentURL = documentURL
        isRecoveringFromOfflinePackageFallback = false
    }

    public func beginOfflinePackageFallback() -> Bool {
        guard !isRecoveringFromOfflinePackageFallback else { return false }
        isRecoveringFromOfflinePackageFallback = true
        return true
    }

    public func updateManagedHTMLAppDocumentURL(_ documentURL: URL?) {
        managedHTMLAppDocumentURL = documentURL
        jsBridge.updateManagedHTMLAppDocumentURL(documentURL)
    }

    public func endManagedHTMLAppSession() {
        jsBridge.endManagedHTMLAppSession()
        managedHTMLAppID = nil
        managedHTMLAppDocumentURL = nil
    }
}

// MARK: - WKWebViewConfiguration Extension

/// A host-owned hook for immersive browser instances. `install` runs after the
/// native bridge is bound but before the initial navigation starts, so product
/// code can safely add document-start scripts and dedicated message handlers.
public protocol WebBrowserHostExtension: AnyObject {
    func install(on webView: WKWebView, bridge: WebJavaScriptBridge)
}

extension WKWebViewConfiguration {
    /// 创建默认配置，返回配置和 bridge
    internal static func createDefault() -> (WKWebViewConfiguration, WebJavaScriptBridge) {
        let config = WKWebViewConfiguration()

        // 1. 数据存储配置
        config.websiteDataStore = WKWebsiteDataStore.default()

        // 2. User content controller. Hosts that enable the bridge must apply
        // their product allowlist before any managed page can invoke actions.
        let userContentController = WKUserContentController()
        let bridge = WebJavaScriptBridge()
        if WebBridgeHostCapabilityPolicy.nativeBridgeEnabled {
            if let scriptURL = Bundle(for: WebBrowserBundleFinder.self)
                .url(forResource: "WebBridgeKitResources", withExtension: "bundle")
                .flatMap({ Bundle(url: $0) })?
                .url(forResource: "WebBridge", withExtension: "js"),
               let script = try? String(contentsOf: scriptURL) {
                let userScript = WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
                userContentController.addUserScript(userScript)
            }
            userContentController.add(bridge, name: "BarkBridge")
        }

        config.userContentController = userContentController
        DrelWebRuntimeContract.install(on: config)

        // 3. 偏好设置
        let preferences = WKPreferences()
        preferences.javaScriptCanOpenWindowsAutomatically = true
        let webpagePreferences = WKWebpagePreferences()
        webpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences = webpagePreferences
        // 允许跨域访问本地文件 (用于测试本地 HTML)
        config.setValue(true, forKey: "allowUniversalAccessFromFileURLs")
        preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        config.preferences = preferences

        // 4. 媒体播放策略
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true

        // 5. 注册自定义 Scheme Handler
        ManifestURLSchemeHandler.register(to: config, scheme: "custom")
        ManifestURLSchemeHandler.register(to: config, scheme: "wb-resource")
        config.setURLSchemeHandler(WebBlobURLSchemeHandler(), forURLScheme: WebBlobURLSchemeHandler.scheme)

        return (config, bridge)
    }
}
