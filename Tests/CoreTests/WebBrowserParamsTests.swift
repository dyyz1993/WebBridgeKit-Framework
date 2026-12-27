//
//  WebBrowserParamsTests.swift
//  WebBridgeKitTests
//

import XCTest
import WebKit
@testable import WebBridgeKit

final class WebBrowserParamsTests: XCTestCase {
    /// Only the offline-package test needs WebKit's file read grant.
    /// Warm it up in that test so it also works when run in isolation.
    @MainActor
    private func warmUpFileLoading() {
        let configuration = WKWebViewConfiguration()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wbk-file-warm-up-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for attempt in 0..<3 {
            let finished = expectation(description: "warm-up \(attempt)")
            let probe = DrelRuntimeNavigationProbe { finished.fulfill() }
            webView.navigationDelegate = probe
            let document = directory.appendingPathComponent("warm-\(attempt).html")
            try? "<html><body>warm</body></html>".write(to: document, atomically: true, encoding: .utf8)
            webView.loadFileURL(document, allowingReadAccessTo: directory)
            let outcome = XCTWaiter.wait(for: [finished], timeout: 4)
            withExtendedLifetime(probe) {}
            if outcome == .completed { return }
        }
    }

    @MainActor
    func testDefaultStartupAppSuppressesDelayedSessionRestore() {
        XCTAssertFalse(DrelStartupNavigationPolicy.shouldRestoreRecentSession(
            isUITesting: false,
            explicitlyEnablesUITestRestore: false,
            launchedFromRemoteNotification: false,
            hasDefaultStartupApp: true
        ))
        XCTAssertTrue(DrelStartupNavigationPolicy.shouldRestoreRecentSession(
            isUITesting: false,
            explicitlyEnablesUITestRestore: false,
            launchedFromRemoteNotification: false,
            hasDefaultStartupApp: false
        ))
    }

    func testDrelUserAgentApplicationNameHasStableVersionedContract() {
        let value = DrelWebRuntimeContract.applicationNameForUserAgent(
            appVersion: "1.4.0",
            buildNumber: "64",
            screenWidth: 393,
            screenHeight: 852,
            displayScale: 3,
            bridgeEnabled: false
        )

        XCTAssertEqual(
            value,
            "Drel/1.4.0 (Build/64; Screen/393x852; DPR/3; Container/1; Offline/1; Bridge/0) WebBridgeKit/1"
        )
    }

    func testDrelRuntimeBootstrapDetectsLocalPackagesAndReportsLiveViewport() {
        let script = DrelWebRuntimeContract.runtimeBootstrapScript(
            appVersion: "1.4.0",
            buildNumber: "64",
            bridgeEnabled: false
        )

        XCTAssertTrue(script.contains("'DrelRuntime'"))
        XCTAssertTrue(script.contains("location.protocol === 'file:'"))
        XCTAssertTrue(script.contains("offline-package"))
        XCTAssertTrue(script.contains("window.innerWidth"))
        XCTAssertTrue(script.contains("window.visualViewport"))
        XCTAssertTrue(script.contains("bridgeVersion: { value: '0'"))
        XCTAssertFalse(script.contains("window.webkit.messageHandlers"))
    }

    func testDrelPresentationScriptUsesCanonicalDisplayMode() {
        XCTAssertEqual(
            DrelWebRuntimeContract.presentationScript(for: .modal),
            "window.__drelPresentation = 'modal';"
        )
        XCTAssertEqual(
            DrelWebRuntimeContract.presentationScript(for: .normal),
            "window.__drelPresentation = 'normal';"
        )
    }

    /// Immersive pages run edge to edge with no scroll inset, so the script
    /// must hand them the Home Indicator height and lift bottom-pinned bars
    /// that do not pad for it themselves. Normal/modal pages get none of this.
    func testImmersivePresentationScriptExposesSafeAreaBottom() {
        let script = DrelWebRuntimeContract.presentationScript(for: .immersive)
        XCTAssertTrue(script.hasPrefix("window.__drelPresentation = 'immersive';"))
        XCTAssertTrue(script.contains("--drel-safe-area-bottom"))
        XCTAssertTrue(script.contains("window.__drelSafeAreaBottom"))
        XCTAssertTrue(script.contains("data-drel-bottom-bar"))
        XCTAssertTrue(script.contains("env(safe-area-inset-bottom"))
        XCTAssertFalse(
            DrelWebRuntimeContract.presentationScript(for: .normal).contains("safe-area"),
            "normal mode must not carry the immersive helper"
        )
    }

    /// The inset has to reach every document: a committed navigation starts a
    /// fresh JavaScript context, so an unchanged inset must still be published
    /// again after `invalidateDocument()`, while repeated layout passes within
    /// one document must not re-evaluate the same script.
    func testSafeAreaInsetPublisherRepublishesPerDocument() {
        var publisher = DrelSafeAreaInsetPublisher()

        let first = publisher.script(forBottomInset: 34)
        XCTAssertEqual(first, DrelSafeAreaInsetPublisher.javaScript(bottomInset: 34))
        XCTAssertTrue(first?.contains("__drelSafeAreaBottom = 34.0") == true)
        XCTAssertTrue(first?.contains("'--drel-safe-area-bottom', '34.0px'") == true)

        XCTAssertNil(publisher.script(forBottomInset: 34), "same document, same inset: nothing to do")
        XCTAssertEqual(
            publisher.script(forBottomInset: 21),
            DrelSafeAreaInsetPublisher.javaScript(bottomInset: 21),
            "a layout change publishes the new inset"
        )

        publisher.invalidateDocument()
        XCTAssertEqual(
            publisher.script(forBottomInset: 21),
            DrelSafeAreaInsetPublisher.javaScript(bottomInset: 21),
            "a new document receives the inset again even though it did not change"
        )
        XCTAssertNil(publisher.script(forBottomInset: 21))
    }

    @MainActor
    func testDrelRuntimeInstallationIsCompleteBeforeWebViewCreation() {
        let configuration = WKWebViewConfiguration()

        DrelWebRuntimeContract.install(on: configuration)

        XCTAssertTrue(configuration.applicationNameForUserAgent?.contains("Drel/") == true)
        XCTAssertTrue(configuration.applicationNameForUserAgent?.contains("Screen/") == true)
        XCTAssertTrue(configuration.applicationNameForUserAgent?.contains("Container/1") == true)
        XCTAssertTrue(configuration.applicationNameForUserAgent?.contains("WebBridgeKit/1") == true)
        XCTAssertTrue(configuration.userContentController.userScripts.contains {
            $0.injectionTime == .atDocumentStart && $0.source.contains("'DrelRuntime'")
        })
    }

    // MARK: - Immersive bottom-bar lifting (real WKWebView)

    /// These self-contained documents test layout and script injection. Loading
    /// them from memory avoids WebKit's per-file read grants and temporary files.
    @MainActor
    private func immersiveProbe(
        markup: String,
        inset: Double = 34,
        reportScript: String = WebBrowserParamsTests.probeReportScript
    ) async throws -> [String: Any] {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        let (webView, signal) = try await startLayoutView(until: deadline)
        let controller = webView.configuration.userContentController
        defer {
            controller.removeScriptMessageHandler(forName: "layoutReady")
            webView.stopLoading()
        }
        try Task.checkCancellation()
        controller.addUserScript(WKUserScript(
            source: "window.__drelSafeAreaBottom = \(inset);",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        controller.addUserScript(WKUserScript(
            source: DrelWebRuntimeContract.presentationScript(for: .immersive),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        // Load the actual fixture exactly once. Wait for its own load event
        // before evaluating JavaScript, never the initial about:blank page.
        let document = markup.replacingOccurrences(of: "<html>", with: "<html data-layout-probe='fixture'>")
        webView.loadHTMLString(document, baseURL: nil)
        while !signal.fixtureReady {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw LayoutError.documentLoadTimedOut }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let evaluated = expectation(description: "probe evaluated")
        var report: [String: Any]?
        var evaluationError: Error?
        webView.evaluateJavaScript(reportScript) { value, error in
            report = value as? [String: Any]
            evaluationError = error
            evaluated.fulfill()
        }
        await fulfillment(of: [evaluated], timeout: 10)

        XCTAssertNil(evaluationError)
        return try XCTUnwrap(report)
    }

    private enum LayoutError: Error {
        case webContentUnavailable
        case documentLoadTimedOut
    }

    @MainActor
    private final class LayoutSignal: NSObject, WKScriptMessageHandler {
        private(set) var started = false
        private(set) var fixtureReady = false

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let stage = message.body as? String else { return }
            if stage == "start" { started = true }
            if started && stage == "fixture" { fixtureReady = true }
        }
    }

    /// Start a second empty page if WebContent is slow. Keep the first one
    /// eligible until either is ready or the shared document deadline expires.
    @MainActor
    private func startLayoutView(until deadline: TimeInterval) async throws -> (WKWebView, LayoutSignal) {
        let script = WKUserScript(source: """
        window.addEventListener('load', function () {
          const stage = document.documentElement.getAttribute('data-layout-probe');
          if (stage && document.readyState === 'complete') {
            window.webkit.messageHandlers.layoutReady.postMessage(stage);
          }
        }, { once: true });
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        var pending: [(view: WKWebView, signal: LayoutSignal)] = []
        defer {
            for (view, _) in pending {
                view.configuration.userContentController.removeScriptMessageHandler(forName: "layoutReady")
                view.stopLoading()
            }
        }

        let fallbackTime = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            if let ready = pending.firstIndex(where: { $0.signal.started }) {
                // Transfer only the selected view to immersiveProbe for the real document.
                return pending.remove(at: ready)
            }
            if pending.isEmpty || (pending.count == 1 && ProcessInfo.processInfo.systemUptime >= fallbackTime) {
                let configuration = WKWebViewConfiguration()
                let signal = LayoutSignal()
                let controller = configuration.userContentController
                controller.add(signal, name: "layoutReady")
                controller.addUserScript(script)
                let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 393, height: 700), configuration: configuration)
                pending.append((view, signal))
                view.loadHTMLString("<!doctype html><html data-layout-probe='start'><body></body></html>", baseURL: nil)
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw LayoutError.webContentUnavailable
    }

    private static var probeReportScript: String {
        """
        (function () {
          function bars(selector) {
            return Array.prototype.slice.call(document.querySelectorAll(selector))
              .map(function (el) {
                var cs = getComputedStyle(el);
                return {
                  id: el.id,
                  tagged: el.hasAttribute('data-drel-bottom-bar'),
                  paddingBottom: cs.paddingBottom,
                  bottom: Math.round(el.getBoundingClientRect().bottom),
                  height: Math.round(el.getBoundingClientRect().height)
                };
              });
          }
          return {
            viewportHeight: window.innerHeight,
            inset: getComputedStyle(document.documentElement).getPropertyValue('--drel-safe-area-bottom').trim(),
            footers: bars('#foot'),
            bars: bars('#bar'),
            children: bars('#child')
          };
        })()
        """
    }

    private var flexFooterDocument: String {
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
        + "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1,viewport-fit=cover\">"
        + "<style>html,body{margin:0;height:100%;background:#111;overflow:hidden}"
        + "#app{display:flex;flex-direction:column;height:100%}main{flex:1}"
        + "#foot{padding:14px;background:#456}#child{display:block;padding:14px 18px;font-size:16px}"
        + "</style></head><body><div id=\"app\"><main>main</main>"
        + "<footer id=\"foot\"><span id=\"child\">去钓鱼</span></footer></div></body></html>"
    }

    private var pinnedBarDocument: String {
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
        + "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1,viewport-fit=cover\">"
        + "<style>html,body{margin:0;height:100%;background:#111;overflow:hidden}"
        + "#wrap{position:relative;height:100%}"
        + "#bar{position:absolute;left:0;right:0;bottom:0;padding:14px;background:#456}"
        + "</style></head><body><div id=\"wrap\"><div id=\"bar\">喂鱼</div></div></body></html>"
    }

    /// A flex footer in normal flow is the element that gets lifted on a page
    /// that does not scroll: the footer is tagged (not its full-height wrapper,
    /// not its own child), and the child content ends above the indicator.
    @MainActor
    func testImmersiveScriptLiftsAFlowFooterOnANonScrollingPage() async throws {
        let report = try await immersiveProbe(markup: flexFooterDocument)
        XCTAssertEqual(report["viewportHeight"] as? Int, 700)
        XCTAssertEqual(report["inset"] as? String, "34px")

        let footers = report["footers"] as? [[String: Any]] ?? []
        XCTAssertEqual(footers.count, 1)
        XCTAssertEqual(footers.first?["tagged"] as? Bool, true, "the flex footer must be tagged")
        XCTAssertEqual(footers.first?["paddingBottom"] as? String, "34px")
        XCTAssertEqual(footers.first?["bottom"] as? Int, 700, "the footer still ends at the viewport bottom; its padding grew")
        XCTAssertGreaterThan(footers.first?["height"] as? Int ?? 0, 34 + 14, "footer = own padding + lifted padding")

        let children = report["children"] as? [[String: Any]] ?? []
        XCTAssertEqual(children.first?["tagged"] as? Bool, false, "the child is lifted through its parent, not padded on its own")
        XCTAssertLessThanOrEqual(children.first?["bottom"] as? Int ?? 700, 700 - 34, "child content sits above the indicator")
    }

    /// A bar pinned with `bottom: 0` keeps the 1.4.3 behaviour.
    @MainActor
    func testImmersiveScriptLiftsAPinnedBar() async throws {
        let report = try await immersiveProbe(markup: pinnedBarDocument)
        let bars = report["bars"] as? [[String: Any]] ?? []
        XCTAssertEqual(bars.count, 1)
        XCTAssertEqual(bars.first?["tagged"] as? Bool, true)
        XCTAssertEqual(bars.first?["paddingBottom"] as? String, "34px")
    }

    /// A chat shell whose composer already pads for the indicator (VOT reads
    /// `env(safe-area-inset-bottom)`) must be left alone: the stage wrapper
    /// under the status bar is not a footer, and absolutely positioned message
    /// controls elsewhere on the page are not bottom bars.
    @MainActor
    func testImmersiveScriptLeavesASelfPaddedShellAlone() async throws {
        let report = try await immersiveProbe(markup: selfPaddedShellDocument, reportScript: Self.selfPaddedReportScript)
        let elements = report["elements"] as? [[String: Any]] ?? []
        XCTAssertEqual(
            elements.map { $0["id"] as? String },
            ["stage", "chat", "composer", "actions"],
            "probe lists every shell element"
        )
        for element in elements {
            XCTAssertFalse(element["tagged"] as? Bool ?? true, "\(element["id"] ?? "") must not be tagged")
        }
        let composer = elements.first { $0["id"] as? String == "composer" }
        XCTAssertEqual(composer?["paddingBottom"] as? String, "34px", "the page's own padding is untouched")
        XCTAssertEqual(composer?["bottom"] as? Int, 700, "the composer still ends at the viewport bottom")
    }

    private static var selfPaddedReportScript: String {
        """
        (function () {
          return {
            elements: ['stage', 'chat', 'composer', 'actions'].map(function (id) {
              var el = document.getElementById(id);
              var cs = getComputedStyle(el);
              return {
                id: id,
                tagged: el.hasAttribute('data-drel-bottom-bar'),
                paddingBottom: cs.paddingBottom,
                bottom: Math.round(el.getBoundingClientRect().bottom)
              };
            })
          };
        })()
        """
    }

    private var selfPaddedShellDocument: String {
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
        + "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1,viewport-fit=cover\">"
        + "<style>html,body{margin:0;height:100%;background:#111;overflow:hidden}"
        + "#app{height:100%;padding-top:47px;box-sizing:border-box}"
        + "#stage{height:100%}#chat{display:flex;flex-direction:column;height:100%}"
        + "#messages{flex:1;overflow:auto;position:relative}"
        + "#composer{padding:4px 12px 34px}"
        + "#actions{position:absolute;top:8px;right:8px;width:44px;height:44px}"
        + "</style></head><body><div id=\"app\"><div id=\"stage\"><div id=\"chat\">"
        + "<div id=\"messages\"><p>message</p><div id=\"actions\">a</div></div>"
        + "<div id=\"composer\"><textarea></textarea></div>"
        + "</div></div></div></body></html>"
    }

    @MainActor
    func testLocalPackageReadsOfflineRuntimePresentationViewportAndUserAgent() throws {
        warmUpFileLoading()
        let configuration = WKWebViewConfiguration()
        DrelWebRuntimeContract.install(on: configuration)
        configuration.userContentController.addUserScript(WKUserScript(
            source: DrelWebRuntimeContract.presentationScript(for: .immersive),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 393, height: 700), configuration: configuration)
        let loaded = expectation(description: "local package loaded")
        let navigationProbe = DrelRuntimeNavigationProbe { loaded.fulfill() }
        webView.navigationDelegate = navigationProbe

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let document = directory.appendingPathComponent("index.html")
        try "<html><body>Drel runtime probe</body></html>".write(to: document, atomically: true, encoding: .utf8)

        webView.loadFileURL(document, allowingReadAccessTo: directory)
        wait(for: [loaded], timeout: 5)

        let evaluated = expectation(description: "runtime evaluated")
        var runtime: [String: Any]?
        var evaluationError: Error?
        webView.evaluateJavaScript("""
        ({
          runtime: window.DrelRuntime.runtime,
          offline: window.DrelRuntime.isOfflinePackage,
          presentation: window.DrelRuntime.presentation,
          viewportWidth: window.DrelRuntime.viewport.width,
          viewportHeight: window.DrelRuntime.viewport.height,
          userAgent: navigator.userAgent
        })
        """) { value, error in
            runtime = value as? [String: Any]
            evaluationError = error
            evaluated.fulfill()
        }
        wait(for: [evaluated], timeout: 5)

        XCTAssertNil(evaluationError)
        XCTAssertEqual(runtime?["runtime"] as? String, "offline-package")
        XCTAssertEqual(runtime?["offline"] as? Bool, true)
        XCTAssertEqual(runtime?["presentation"] as? String, "immersive")
        XCTAssertGreaterThan((runtime?["viewportWidth"] as? NSNumber)?.doubleValue ?? 0, 0)
        XCTAssertGreaterThan((runtime?["viewportHeight"] as? NSNumber)?.doubleValue ?? 0, 0)
        XCTAssertTrue((runtime?["userAgent"] as? String)?.contains("Drel/") == true)
        withExtendedLifetime(navigationProbe) {}
    }

    // MARK: - Default Initialization

    func testDefaultInitialization() {
        let params = WebBrowserParams()

        XCTAssertEqual(params.displayMode, .normal)
        XCTAssertEqual(params.showMask, true)
        XCTAssertEqual(params.clickMaskCloses, true)
        XCTAssertEqual(params.showCloseButton, true)
        XCTAssertEqual(params.hideNavigationBar, false)
        XCTAssertEqual(params.hideStatusBar, false)
        XCTAssertTrue(params.hideTabBar)
        XCTAssertEqual(params.disableSwipeBack, false)
        XCTAssertEqual(params.allowJavaScriptClose, true)
        XCTAssertNil(params.customTitle)
        XCTAssertEqual(params.debugMode, false)
        XCTAssertNil(params.payload)
    }

    func testDefaultStaticProperty() {
        let params = WebBrowserParams.default
        XCTAssertEqual(params.displayMode, .normal)
        XCTAssertTrue(params.hideTabBar)
    }

    func testNormalModeCanExplicitlyKeepTheTabBar() throws {
        XCTAssertFalse(WebBrowserParams(hideTabBar: false).hideTabBar)
        let regular = try XCTUnwrap(URL(string: "https://example.com"))
        let visible = try XCTUnwrap(URL(string: "https://example.com?hidetabbar=false"))
        XCTAssertTrue(WebBrowserParams.from(url: regular).hideTabBar)
        XCTAssertFalse(WebBrowserParams.from(url: visible).hideTabBar)
    }

    // MARK: - Custom Initialization

    func testCustomInitialization() {
        let params = WebBrowserParams(
            displayMode: .modal,
            showMask: false,
            clickMaskCloses: false,
            showCloseButton: false,
            hideNavigationBar: true,
            hideStatusBar: true,
            hideTabBar: true,
            disableSwipeBack: true,
            allowJavaScriptClose: false,
            customTitle: "Test Title",
            debugMode: true,
            payload: ["key": "value"]
        )

        XCTAssertEqual(params.displayMode, .modal)
        XCTAssertEqual(params.showMask, false)
        XCTAssertEqual(params.clickMaskCloses, false)
        XCTAssertEqual(params.showCloseButton, false)
        XCTAssertEqual(params.hideNavigationBar, true)
        XCTAssertEqual(params.hideStatusBar, true)
        XCTAssertEqual(params.hideTabBar, true)
        XCTAssertEqual(params.disableSwipeBack, true)
        XCTAssertEqual(params.allowJavaScriptClose, false)
        XCTAssertEqual(params.customTitle, "Test Title")
        XCTAssertEqual(params.debugMode, true)
        XCTAssertEqual(params.payload?["key"], "value")
    }

    // MARK: - DisplayMode

    func testDisplayModeFromNormal() {
        XCTAssertEqual(WebBrowserParams.DisplayMode.from(string: "normal"), .normal)
    }

    func testDisplayModeFromImmersive() {
        XCTAssertEqual(WebBrowserParams.DisplayMode.from(string: "immersive"), .immersive)
    }

    func testDisplayModeFromModal() {
        XCTAssertEqual(WebBrowserParams.DisplayMode.from(string: "modal"), .modal)
    }

    func testDisplayModeFromUnknown() {
        XCTAssertEqual(WebBrowserParams.DisplayMode.from(string: "unknown"), .normal)
    }

    func testDisplayModeFromEmpty() {
        XCTAssertEqual(WebBrowserParams.DisplayMode.from(string: ""), .normal)
    }

    func testDisplayModeCaseInsensitive() {
        XCTAssertEqual(WebBrowserParams.DisplayMode.from(string: "IMMERSIVE"), .immersive)
        XCTAssertEqual(WebBrowserParams.DisplayMode.from(string: "Modal"), .modal)
    }

    func testDisplayModeRawValues() {
        XCTAssertEqual(WebBrowserParams.DisplayMode.normal.rawValue, "normal")
        XCTAssertEqual(WebBrowserParams.DisplayMode.immersive.rawValue, "immersive")
        XCTAssertEqual(WebBrowserParams.DisplayMode.modal.rawValue, "modal")
    }

    // MARK: - ModalSize

    func testModalSizeFromFullscreen() {
        XCTAssertEqual(WebBrowserParams.ModalSize.from(string: "fullscreen"), .fullscreen)
    }

    func testModalSizeFromHalf() {
        XCTAssertEqual(WebBrowserParams.ModalSize.from(string: "half"), .half)
    }

    func testModalSizeFromUnknown() {
        if case .percent(let w, let h) = WebBrowserParams.ModalSize.from(string: "custom") {
            XCTAssertEqual(w, "80%")
            XCTAssertEqual(h, "80%")
        } else {
            XCTFail("Expected percent modal size")
        }
    }

    // MARK: - CloseReason

    func testCloseReasonFromStrings() {
        XCTAssertEqual(WebBrowserParams.CloseReason.from(string: "userAction"), .userAction)
        XCTAssertEqual(WebBrowserParams.CloseReason.from(string: "javascript"), .javascript)
        XCTAssertEqual(WebBrowserParams.CloseReason.from(string: "system_gesture"), .systemGesture)
        XCTAssertEqual(WebBrowserParams.CloseReason.from(string: "background_tap"), .backgroundTap)
        XCTAssertEqual(WebBrowserParams.CloseReason.from(string: "timeout"), .timeout)
        XCTAssertEqual(WebBrowserParams.CloseReason.from(string: "error"), .error)
    }

    func testCloseReasonFromUnknown() {
        XCTAssertEqual(WebBrowserParams.CloseReason.from(string: "unknown"), .userAction)
    }

    // MARK: - from(url:) Factory

    func testFromURLWithNoQuery() {
        let url = URL(string: "https://example.com")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.displayMode, .normal)
        XCTAssertEqual(params.showMask, true)
    }

    func testFromURLWithDisplayMode() {
        let url = URL(string: "https://example.com?mode=immersive")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.displayMode, .immersive)
        XCTAssertEqual(params.hideTabBar, true)
    }

    func testFromURLWithModalMode() {
        let url = URL(string: "https://example.com?mode=modal&modal=fullscreen")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.displayMode, .modal)
        XCTAssertEqual(params.modalSize, .fullscreen)
    }

    func testFromURLWithBooleanFlags() {
        let url = URL(string: "https://example.com?mask=false&clickmaskclose=false&closebutton=false&hidenavbar=true&hidestatusbar=true&hidetabbar=true&disableswipeback=true&allowclose=false")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.showMask, false)
        XCTAssertEqual(params.clickMaskCloses, false)
        XCTAssertEqual(params.showCloseButton, false)
        XCTAssertEqual(params.hideNavigationBar, true)
        XCTAssertEqual(params.hideStatusBar, true)
        XCTAssertEqual(params.hideTabBar, true)
        XCTAssertEqual(params.disableSwipeBack, true)
        XCTAssertEqual(params.allowJavaScriptClose, false)
    }

    func testFromURLWithBooleanShortFlags() {
        let url = URL(string: "https://example.com?mask=1&closebutton=0")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.showMask, true)
        XCTAssertEqual(params.showCloseButton, false)
    }

    func testFromURLWithCustomTitle() {
        let url = URL(string: "https://example.com?title=My%20Page")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.customTitle, "My Page")
    }

    func testFromURLWithDebugMode() {
        let url = URL(string: "https://example.com?debugmode=true")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.debugMode, true)
    }

    func testFromURLWithOrientationPortrait() {
        let url = URL(string: "https://example.com?orientation=portrait")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.orientation, .portrait)
    }

    func testFromURLWithOrientationLandscape() {
        let url = URL(string: "https://example.com?orientation=landscape")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.orientation, .landscape)
    }

    func testFromURLWithWidthAndHeight() {
        let url = URL(string: "https://example.com?width=90%&height=70%")!
        let params = WebBrowserParams.from(url: url)

        if case .percent(let w, let h) = params.modalSize {
            XCTAssertEqual(w, "90%")
            XCTAssertEqual(h, "70%")
        } else {
            XCTFail("Expected percent modal size")
        }
    }

    // MARK: - Immersive Mode Auto-Hides TabBar

    func testImmersiveModeAutoHidesTabBar() {
        let url = URL(string: "https://example.com?mode=immersive&hidetabbar=false")!
        let params = WebBrowserParams.from(url: url)

        XCTAssertEqual(params.displayMode, .immersive)
        XCTAssertEqual(params.hideTabBar, true)
    }

    // MARK: - ModalConfig

    func testModalConfigDefault() {
        let config = WebBrowserParams.ModalConfig.default
        XCTAssertEqual(config.widthPercent, 0.8)
        XCTAssertEqual(config.heightPercent, 0.8)
        XCTAssertEqual(config.showMask, true)
        XCTAssertEqual(config.cornerRadius, 12)
        XCTAssertEqual(config.shadowOpacity, 0.3)
    }

    func testToModalConfigFullscreen() {
        let params = WebBrowserParams(displayMode: .modal, modalSize: .fullscreen)
        let config = params.toModalConfig()

        XCTAssertEqual(config.widthPercent, 1.0)
        XCTAssertEqual(config.heightPercent, 1.0)
    }

    func testToModalConfigHalf() {
        let params = WebBrowserParams(displayMode: .modal, modalSize: .half)
        let config = params.toModalConfig()

        XCTAssertEqual(config.widthPercent, 1.0)
        XCTAssertEqual(config.heightPercent, 0.5)
    }

    func testToModalConfigPercent() {
        let params = WebBrowserParams(displayMode: .modal, modalSize: .percent(width: "60%", height: "40%"))
        let config = params.toModalConfig()

        XCTAssertEqual(config.widthPercent, 0.6, accuracy: 0.01)
        XCTAssertEqual(config.heightPercent, 0.4, accuracy: 0.01)
    }

    func testToModalConfigInvalidPercentFallsBack() {
        let params = WebBrowserParams(displayMode: .modal, modalSize: .percent(width: "abc", height: "xyz"))
        let config = params.toModalConfig()

        XCTAssertEqual(config.widthPercent, 0.8, accuracy: 0.01)
        XCTAssertEqual(config.heightPercent, 0.8, accuracy: 0.01)
    }
}

private final class DrelRuntimeNavigationProbe: NSObject, WKNavigationDelegate {
    private let onFinish: () -> Void

    init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinish()
    }
}
