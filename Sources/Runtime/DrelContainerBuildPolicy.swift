import Foundation
import UIKit
import WebKit

/// Host-configured capability boundary for a plain web container.
///
/// The SDK is bridge-capable by default; a product host may disable the bridge
/// before its first web view is created.
public enum WebBridgeHostCapabilityPolicy {
    /// Optional runtime override set by the host application at startup.
    public static var containerOnlyOverride: Bool?

    /// Optional per-product action allowlist. When set, every Bridge command
    /// outside this list is rejected before a native handler can run.
    public static var nativeActionAllowlist: Set<String>?

    /// Host-owned resolution for the current registered PWA. The SDK uses it
    /// only for the action declaration model; it cannot create home entries.
    public static var homeScreenContextProvider: (@Sendable (_ documentURL: URL, _ origin: String) -> HTMLAppHomeScreenTarget?)?

    /// Host-owned home-screen activation. The default Bridge handler uses this
    /// so a host can install the behavior without subclassing the handler.
    public static var homeScreenPresenter: HTMLAppHomeScreenPresenter?

    /// Host-owned guide for adding the current app to the iPhone Home Screen.
    /// Triggered by the `addToHomeScreen` Bridge action with
    /// `placement: "phoneHomeScreen"`; the SDK never owns this UI. Called on
    /// the main thread.
    public static var phoneHomeScreenGuidePresenter: ((HTMLAppHomeScreenTarget) -> Void)?

    public static var nativeBridgeEnabled: Bool {
        if let override = containerOnlyOverride {
            return !override
        }
        return true
    }

    static func homeScreenContext(documentURL: URL, origin: String) -> HTMLAppHomeScreenTarget? {
        homeScreenContextProvider?(documentURL, origin)
    }
}

/// Resolves mutually exclusive cold-launch destinations before any delayed UI
/// work is scheduled. An explicit notification or a configured default app
/// owns the launch; a stale recent browser session must never replace either.
public enum DrelStartupNavigationPolicy {
    public static func shouldRestoreRecentSession(
        isUITesting: Bool,
        explicitlyEnablesUITestRestore: Bool,
        launchedFromRemoteNotification: Bool,
        hasDefaultStartupApp: Bool
    ) -> Bool {
        (!isUITesting || explicitlyEnablesUITestRestore)
            && !launchedFromRemoteNotification
            && !hasDefaultStartupApp
    }
}

/// Stable, read-only web runtime contract shared by every Drel web container.
///
/// The user-agent advertises immutable product/capability versions. Dynamic
/// state (local-package execution, presentation mode and viewport size) lives
/// on `window.DrelRuntime`, so rotation, keyboard and future tab containers do
/// not make the user-agent stale.
public enum DrelWebRuntimeContract {
    public static let containerProtocolVersion = "1"
    public static let offlinePackageProtocolVersion = "1"
    public static let bridgeProtocolVersion = "1.0"
    public static let webBridgeKitProtocolVersion = "1"

    public static func applicationNameForUserAgent(
        appVersion: String,
        buildNumber: String,
        screenWidth: Int,
        screenHeight: Int,
        displayScale: CGFloat,
        bridgeEnabled: Bool
    ) -> String {
        let scale = displayScale.rounded() == displayScale
            ? String(Int(displayScale))
            : String(format: "%.2f", Double(displayScale))
        let bridgeVersion = bridgeEnabled ? bridgeProtocolVersion : "0"
        return "Drel/\(appVersion) (Build/\(buildNumber); Screen/\(screenWidth)x\(screenHeight); DPR/\(scale); Container/\(containerProtocolVersion); Offline/\(offlinePackageProtocolVersion); Bridge/\(bridgeVersion)) WebBridgeKit/\(webBridgeKitProtocolVersion)"
    }

    public static func runtimeBootstrapScript(
        appVersion: String,
        buildNumber: String,
        bridgeEnabled: Bool
    ) -> String {
        let bridgeVersion = bridgeEnabled ? bridgeProtocolVersion : "0"
        return """
        (() => {
          const runtime = {};
          const isOfflinePackage = () => location.protocol === 'file:' || location.protocol === 'drel-app:';
          const liveScreen = () => Object.freeze({
            width: window.screen.width,
            height: window.screen.height,
            devicePixelRatio: window.devicePixelRatio
          });
          const liveViewport = () => Object.freeze({
            width: window.innerWidth,
            height: window.innerHeight,
            visualWidth: window.visualViewport ? window.visualViewport.width : window.innerWidth,
            visualHeight: window.visualViewport ? window.visualViewport.height : window.innerHeight
          });
          Object.defineProperties(runtime, {
            appVersion: { value: '\(escapedForSingleQuotedJavaScript(appVersion))', enumerable: true },
            buildNumber: { value: '\(escapedForSingleQuotedJavaScript(buildNumber))', enumerable: true },
            containerVersion: { value: '\(containerProtocolVersion)', enumerable: true },
            offlinePackageVersion: { value: '\(offlinePackageProtocolVersion)', enumerable: true },
            bridgeVersion: { value: '\(bridgeVersion)', enumerable: true },
            webBridgeKitVersion: { value: '\(webBridgeKitProtocolVersion)', enumerable: true },
            runtime: { get: () => isOfflinePackage() ? 'offline-package' : 'web', enumerable: true },
            isOfflinePackage: { get: isOfflinePackage, enumerable: true },
            presentation: { get: () => window.__drelPresentation || 'normal', enumerable: true },
            screen: { get: liveScreen, enumerable: true },
            viewport: { get: liveViewport, enumerable: true }
          });
          Object.freeze(runtime);
          Object.defineProperty(window, 'DrelRuntime', {
            value: runtime,
            writable: false,
            configurable: false,
            enumerable: true
          });
        })();
        """
    }

    /// Document-start script that tells the page how it is presented.
    ///
    /// In immersive mode the web view runs edge to edge with
    /// `contentInsetAdjustmentBehavior = .never`, so a page's own bottom bar
    /// (for example `position:absolute; bottom:0`) lands under the Home
    /// Indicator unless it uses `env(safe-area-inset-bottom)`. Pages that
    /// declare `viewport-fit=cover` are expected to do that, but many do not.
    /// The host therefore exposes the inset as a CSS variable and nudges
    /// fixed/absolute bottom bars that have no safe-area padding of their own.
    /// Pages that already handle the inset are left untouched.
    public static func presentationScript(for displayMode: WebBrowserParams.DisplayMode) -> String {
        let presentation = "window.__drelPresentation = '\(displayMode.rawValue)';"
        guard displayMode == .immersive else { return presentation }
        return presentation + """

        (function () {
          function install() {
            if (!document.documentElement) return;
            var root = document.documentElement;
            function expose() {
              var inset = window.__drelSafeAreaBottom || 0;
              root.style.setProperty('--drel-safe-area-bottom', inset + 'px');
            }
            expose();
            if (!document.getElementById('drel-safe-area-style')) {
              var style = document.createElement('style');
              style.id = 'drel-safe-area-style';
              style.textContent =
                ':root{--drel-safe-area-bottom:0px;}' +
                '@supports (padding: max(0px)) {' +
                '  [data-drel-bottom-bar] { padding-bottom: max(env(safe-area-inset-bottom, 0px), var(--drel-safe-area-bottom)) !important; }' +
                '}';
              document.head ? document.head.appendChild(style) : root.appendChild(style);
            }
            // Tag the element that sits on the Home Indicator with no safe-area
            // padding of its own, so the rule above can lift it off:
            //  - anything pinned there with `bottom: 0` (fixed/absolute), or
            //  - on a page that does not scroll, the last element in normal
            //    flow that touches the bottom edge (a flex/grid footer). A
            //    scrollable page is left alone: its last rows are reachable by
            //    scrolling, and a sticky/fixed bar there is already covered.
            function tag() {
              var all = document.body ? document.body.querySelectorAll('*') : [];
              var threshold = 24;
              var viewportHeight = window.innerHeight;
              // A descendant of the bottom band that already pads for the
              // indicator means the page handles the inset itself.
              function padsForIndicator(node) {
                var style = getComputedStyle(node);
                return (parseFloat(style.paddingBottom) || 0) > threshold ||
                  (parseFloat(style.marginBottom) || 0) > threshold ||
                  (parseFloat(style.bottom) || 0) > threshold;
              }
              function descendantHandles(el) {
                var descendants = el.querySelectorAll('*');
                for (var d = 0; d < descendants.length; d++) {
                  var node = descendants[d];
                  var rect = node.getBoundingClientRect();
                  if (rect.height === 0 || viewportHeight - rect.bottom > threshold) continue;
                  if (padsForIndicator(node)) return true;
                }
                return false;
              }
              var pageScrolls = Math.max(
                document.documentElement.scrollHeight,
                document.body ? document.body.scrollHeight : 0
              ) > viewportHeight + 1;
              var touchesBottom = [];
              for (var j = 0; j < all.length; j++) {
                var candidate = all[j];
                var candidateRect = candidate.getBoundingClientRect();
                if (candidateRect.height === 0 || candidateRect.width === 0) continue;
                if (viewportHeight - candidateRect.bottom > threshold) continue;
                touchesBottom.push(candidate);
              }
              var flowFooters = [];
              if (!pageScrolls) {
                // Pick the shallowest in-flow element that touches the bottom
                // and is not a full-height wrapper: padding the wrapper would
                // overflow (its height is fixed), padding a leaf would grow it
                // below its own text, while padding the footer lifts its
                // content and keeps its background under the indicator.
                var best = null;
                var bestDepth = Infinity;
                for (var k = 0; k < touchesBottom.length; k++) {
                  var flow = touchesBottom[k];
                  if (flow === document.body || flow === document.documentElement) continue;
                  var flowPosition = getComputedStyle(flow).position;
                  if (flowPosition === 'fixed' || flowPosition === 'absolute') continue;
                  // A wrapper starts below the status bar, so its height falls
                  // just short of the viewport; anything this tall is content,
                  // not a footer.
                  if (flow.getBoundingClientRect().height >= viewportHeight * 0.6) continue;
                  var depth = 0;
                  for (var node = flow; node; node = node.parentElement) depth++;
                  if (depth < bestDepth) { best = flow; bestDepth = depth; }
                }
                if (best) flowFooters.push(best);
              }
              for (var i = 0; i < all.length; i++) {
                var el = all[i];
                if (el.hasAttribute('data-drel-bottom-bar')) continue;
                // Only elements on the Home Indicator can be lifted; an
                // absolutely positioned control elsewhere on the page is not a
                // bottom bar.
                if (touchesBottom.indexOf(el) === -1) continue;
                var cs = getComputedStyle(el);
                if (cs.display === 'none' || cs.visibility === 'hidden') continue;
                var pinned = cs.position === 'fixed' || cs.position === 'absolute';
                if (!pinned && flowFooters.indexOf(el) === -1) continue;
                if (padsForIndicator(el) || descendantHandles(el)) continue;
                el.setAttribute('data-drel-bottom-bar', '');
              }
            }
            tag();
            if (window.MutationObserver && document.body) {
              new MutationObserver(function () { tag(); }).observe(document.body, { childList: true, subtree: true });
            }
            window.addEventListener('resize', expose);
            // The native side publishes the inset after layout, which can be
            // after this script runs; wait briefly for it and re-apply.
            var tries = 0;
            (function waitForInset() {
              if (window.__drelSafeAreaBottom || tries++ > 40) return;
              window.setTimeout(function () { expose(); waitForInset(); }, 100);
            })();
          }
          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', install, { once: true });
          } else {
            install();
          }
        })();
        """
    }

    /// Must run before WKWebView creation so the very first navigation already
    /// carries the Drel product/version token.
    @MainActor
    public static func install(on configuration: WKWebViewConfiguration, bundle: Bundle = .main) {
        let info = bundle.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        let screen = UIScreen.main.bounds.size
        configuration.applicationNameForUserAgent = applicationNameForUserAgent(
            appVersion: version,
            buildNumber: build,
            screenWidth: Int(screen.width),
            screenHeight: Int(screen.height),
            displayScale: UIScreen.main.scale,
            bridgeEnabled: WebBridgeHostCapabilityPolicy.nativeBridgeEnabled
        )
        configuration.userContentController.addUserScript(WKUserScript(
            source: runtimeBootstrapScript(
                appVersion: version,
                buildNumber: build,
                bridgeEnabled: WebBridgeHostCapabilityPolicy.nativeBridgeEnabled
            ),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
    }

    private static func escapedForSingleQuotedJavaScript(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }
}
