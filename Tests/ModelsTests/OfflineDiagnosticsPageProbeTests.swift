import XCTest
import WebKit
@testable import WebBridgeKit

/// Regression coverage for the offline page-readiness probe script.
///
/// The unhosted test bundle installs the production script in the marked
/// page's load handler. Only the duplicate-install assertion needs a separate
/// host evaluation. OfflineVOTDiagnosticsTests covers the app's injection path.
///
/// Pinned behaviors:
/// 1. Media hidden by CSS (display/visibility) must not count as visible
///    content; the previous implementation only excluded the "hidden"
///    attribute.
/// 2. Content that renders after the first evaluation must still be
///    detected by the bounded watch; the previous implementation reported
///    exactly once, so late-rendering pages were misjudged as failed and
///    triggered an unnecessary online fallback.
///
/// Scope: these tests prove the listed DOM strategies. They do not claim
/// the probe is reliable for arbitrary pages (custom zero-size WebGL
/// canvases, shadow-DOM-only trees, or intentionally empty pages still end
/// in the documented timeout/fallback path).
@MainActor
final class OfflineDiagnosticsPageProbeTests: XCTestCase {
    private enum ProbeError: Error {
        case documentLoadTimedOut
        case invalidInlineScript
        case scriptInstallationFailed
    }

    private final class Box {
        var value = false
    }

    private final class MessageRecorder: NSObject, WKScriptMessageHandler {
        var pageReadyReports: [[String: Any]] = []
        var installed: Bool?
        var appendedCount: Int?
        var missedBeforeAppend = false

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            switch body["event"] as? String {
            case "fixtureInstalled":
                installed = body["ok"] as? Bool
            case "pageReady":
                pageReadyReports.append(body)
            case "fixtureAppended":
                missedBeforeAppend = pageReadyReports.first?["keyElementFound"] as? Bool == false
                appendedCount = body["count"] as? Int
            default:
                break
            }
        }
    }

    private var webView: WKWebView?
    private var recorder: MessageRecorder?

    private static var didWarmUpWebContent = false

    override func tearDown() {
        webView = nil
        recorder = nil
        super.tearDown()
    }

    private func makeWebView(
        pageHTML: String = "<!doctype html><html><body></body></html>",
        appending fragment: String? = nil
    ) throws -> MessageRecorder {
        warmUpWebContentIfNeeded()
        let recorder = MessageRecorder()
        let controller = WKUserContentController()
        controller.add(recorder, name: WebViewController.offlineDiagnosticsMessageName)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            configuration: configuration
        )
        self.webView = webView
        self.recorder = recorder

        var script = WebViewController.offlineDiagnosticsScript
        if let fragment {
            // Queue the mutation after the probe's first evaluation, on the same
            // event loop. A second host IPC could arrive outside the watch window.
            let literal = try XCTUnwrap(String(data: JSONEncoder().encode(fragment), encoding: .utf8))
            script += """
            ;(() => {
              setTimeout(() => {
                const wrapper = document.createElement('div');
                wrapper.innerHTML = \(literal);
                document.body.appendChild(wrapper);
                window.webkit.messageHandlers.DrelOfflineDiagnostics.postMessage({
                  event: 'fixtureAppended', count: wrapper.childElementCount
                });
              }, 0);
              return true;
            })()
            """
        }
        // Install the probe once, in the document that will be inspected. A
        // readyState poll followed by a second IPC can stall after navigation.
        guard !script.lowercased().contains("</script") else { throw ProbeError.invalidInlineScript }
        let start = """
        <html data-probe-fixture><head><script>
        window.addEventListener('load', () => {
          if (document.readyState !== 'complete' || !document.documentElement.hasAttribute('data-probe-fixture')) return;
          const channel = window.webkit.messageHandlers.DrelOfflineDiagnostics;
          try {
            \(script)
            ;channel.postMessage({event: 'fixtureInstalled', ok: true});
          } catch (_) {
            channel.postMessage({event: 'fixtureInstalled', ok: false});
          }
        }, {once: true});
        </script></head>
        """
        webView.loadHTMLString(pageHTML.replacingOccurrences(of: "<html>", with: start), baseURL: nil)
        guard pumpUntil(seconds: 30, satisfied: { recorder.installed != nil }) else { throw ProbeError.documentLoadTimedOut }
        guard recorder.installed == true else { throw ProbeError.scriptInstallationFailed }
        return recorder
    }

    private func evaluate(_ script: String, in view: WKWebView) throws -> Any? {
        // The completion can arrive after a timeout. Keep every XCTest
        // assertion in the owning test, never in a delayed WebKit callback.
        var outcome: Result<Any?, Error>?
        view.evaluateJavaScript(script) { value, error in
            if let error {
                outcome = .failure(error)
            } else {
                outcome = .success(value)
            }
        }
        _ = pumpUntil(seconds: 10) { outcome != nil }
        return try XCTUnwrap(outcome, "WebKit did not complete script evaluation").get()
    }

    /// The first WKWebView in an unhosted unit-test process has a slow,
    /// sometimes messageless cold start. A throwaway load settles the
    /// WebContent process so the actual probes run against a warm process.
    private func warmUpWebContentIfNeeded() {
        guard !Self.didWarmUpWebContent else { return }
        Self.didWarmUpWebContent = true
        let warmView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            configuration: WKWebViewConfiguration()
        )
        warmView.loadHTMLString("<!doctype html><html><body>warm</body></html>", baseURL: nil)
        let readyBox = Box()
        _ = pumpUntil(seconds: 40) {
            warmView.evaluateJavaScript("document.readyState === 'complete'") { value, _ in
                readyBox.value = (value as? Bool) == true
            }
            return readyBox.value
        }
        let settle = Date().addingTimeInterval(1.5)
        while Date() < settle {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
    }

    private func pumpUntil(seconds: TimeInterval, satisfied: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if satisfied() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return satisfied()
    }

    private func verifyAppend(_ recorder: MessageRecorder, count: Int) throws {
        _ = pumpUntil(seconds: 10) { recorder.appendedCount != nil }
        let appendedCount = try XCTUnwrap(recorder.appendedCount, "WebKit did not confirm the DOM mutation")
        XCTAssertTrue(recorder.missedBeforeAppend, "Empty page should report a miss before the DOM changes")
        XCTAssertEqual(appendedCount, count)
    }

    func testCSSHiddenMediaDoesNotCountAsVisibleContent() throws {
        let recorder = try makeWebView(
            appending: "<canvas style='display:none' width='300' height='150'></canvas>"
                + "<svg style='visibility:hidden' width='120' height='120'></svg>"
        )
        try verifyAppend(recorder, count: 2)
        let falseSuccess = pumpUntil(seconds: 2.5) {
            recorder.pageReadyReports.contains { ($0["keyElementFound"] as? Bool) == true }
        }
        XCTAssertFalse(
            falseSuccess,
            "CSS-hidden media must not count as visible content: " + recorder.pageReadyReports.description
        )
    }

    func testLateRenderedContentIsDetectedByBoundedWatch() throws {
        let recorder = try makeWebView(appending: "<h1>已加载</h1>")
        try verifyAppend(recorder, count: 1)
        let detected = pumpUntil(seconds: 4) {
            recorder.pageReadyReports.contains { ($0["keyElementFound"] as? Bool) == true }
        }
        XCTAssertTrue(
            detected,
            "Late render inside the watch window must be detected: " + recorder.pageReadyReports.description
        )
    }

    func testImmediatelyVisibleTextReportsReadyOnce() throws {
        let recorder = try makeWebView(
            pageHTML: "<!doctype html><html><body><h1>登录</h1></body></html>"
        )
        let detected = pumpUntil(seconds: 3) {
            recorder.pageReadyReports.contains { ($0["keyElementFound"] as? Bool) == true }
        }
        XCTAssertTrue(detected, "Visible body text should report ready: " + recorder.pageReadyReports.description)
        XCTAssertLessThanOrEqual(
            recorder.pageReadyReports.count,
            1,
            "A ready page must not produce repeated pageReady reports"
        )
    }

    func testScriptGuardsAgainstDoubleInstall() throws {
        let recorder = try makeWebView()
        _ = pumpUntil(seconds: 3) {
            recorder.pageReadyReports.count >= 1
        }
        let reportsAfterFirstInstall = recorder.pageReadyReports.count
        XCTAssertGreaterThan(reportsAfterFirstInstall, 0, "First installation must emit a report")
        let view = try XCTUnwrap(webView)
        let secondRunValue = try evaluate(WebViewController.offlineDiagnosticsScript, in: view)
        XCTAssertNil(secondRunValue, "Guarded second install must return undefined")
        XCTAssertEqual(
            recorder.pageReadyReports.count,
            reportsAfterFirstInstall,
            "Second install must not add reports"
        )
    }
}
