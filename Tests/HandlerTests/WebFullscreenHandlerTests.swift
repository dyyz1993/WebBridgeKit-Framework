import XCTest
import WebKit
@testable import WebBridgeKit

/// `fullscreen` answers the page and tells it what happened, and the host
/// can tell the page when the container moved on its own. Both go through
/// the one event channel every other event uses, which a real web view
/// shows better than a substituted sender.
@MainActor
final class WebFullscreenHandlerTests: XCTestCase {
    private var webView: WKWebView!
    /// Kept alive for the test: the handler and the bridge hold the view weakly.
    private var bridge: WebJavaScriptBridge!

    override func setUp() {
        super.setUp()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        load(Self.listeningPage)
    }

    override func tearDown() {
        webView.stopLoading()
        webView = nil
        bridge = nil
        super.tearDown()
    }

    // MARK: - The page's own call

    func testAPageCallAnnouncesTheChangeItAskedFor() throws {
        let handler = WebFullscreenHandler()
        handler.webView = webView
        var response: [String: Any] = [:]
        handler.handle(body: ["params": ["enabled": true]]) { response = $0 as? [String: Any] ?? [:] }

        assertSuccess(response)
        XCTAssertEqual((response["data"] as? [String: Any])?["fullscreen"] as? Bool, true, "the answer is what it was")
        let announced = try waitForDetail("window.custom")
        XCTAssertEqual(announced["enabled"] as? Bool, true)
        XCTAssertEqual(announced["source"] as? String, "page")
        let events = try waitForEvents(count: 1)
        XCTAssertEqual(events.first?["event"] as? String, "onFullscreenChange")
    }

    func testAMissingBooleanIsRejectedAndAnnouncesNothing() throws {
        let handler = WebFullscreenHandler()
        handler.webView = webView
        var response: [String: Any] = [:]
        handler.handle(body: ["params": ["enabled": "yes"]]) { response = $0 as? [String: Any] ?? [:] }

        assertFailure(response)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(try events().count, 0, "a refused call changes nothing")
        XCTAssertNil(evaluate("window.custom"), "and the listener never ran")
    }

    func testTheNotificationHostsAlreadyListenToIsStillPosted() {
        let handler = WebFullscreenHandler()
        handler.webView = webView
        var posted: [Bool?] = []
        let observer = NotificationCenter.default.addObserver(
            forName: .webBridgeKitFullscreenChanged, object: webView, queue: .main
        ) { note in
            posted.append(note.userInfo?["enabled"] as? Bool)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let answered = expectation(description: "answered")
        handler.handle(body: ["params": ["enabled": false]]) { _ in answered.fulfill() }
        wait(for: [answered], timeout: 5)

        XCTAssertEqual(posted, [false], "the host that only listens for the notice is told as before")
    }

    // MARK: - The host's own change

    func testTheHostAnnouncesItsOwnChange() throws {
        bridge = WebJavaScriptBridge()
        bridge.setWebView(webView)

        bridge.sendFullscreenChange(enabled: false)
        let moved = try waitForDetail("window.custom")
        XCTAssertEqual(moved["enabled"] as? Bool, false)
        XCTAssertEqual(moved["source"] as? String, "host", "a host that says nothing else moved it")

        bridge.sendFullscreenChange(enabled: true, source: .page)
        let both = try waitForEvents(count: 2)
        XCTAssertEqual((both.last?["data"] as? [String: Any])?["source"] as? String, "page")
        XCTAssertEqual((both.last?["data"] as? [String: Any])?["enabled"] as? Bool, true)
    }

    // MARK: - A page that does not listen

    /// What existed before the event: results, and an event receiver that
    /// only forwards as a `bark_…` CustomEvent. Nothing may change for it.
    func testAPageThatDoesNotListenStillGetsItsAnswerAndNoError() throws {
        load(Self.pageWithoutListener)
        let handler = WebFullscreenHandler()
        handler.webView = webView
        var response: [String: Any] = [:]
        handler.handle(body: ["params": ["enabled": true]]) { response = $0 as? [String: Any] ?? [:] }
        assertSuccess(response)

        bridge = WebJavaScriptBridge()
        bridge.setWebView(webView)
        bridge.sendFullscreenChange(enabled: false)
        bridge.sendResultToJS(["success": true, "data": ["fullscreen": true]], callbackId: "7")

        let answer = try XCTUnwrap(waitFor("JSON.stringify(window.answer)") as? String)
        XCTAssertTrue(answer.contains("\"fullscreen\":true"), "the result the page waits for arrives: \(answer)")
        let errors = try XCTUnwrap(waitFor("JSON.stringify(window.errors)") as? String)
        XCTAssertEqual(errors, "[]", "nothing is thrown in a page that never listened")
    }

    // MARK: - Fixtures

    /// Records every event and the detail of `bark_onFullscreenChange`.
    private static var listeningPage: String {
        """
        <!doctype html><html><head><script>
        window.events = [];
        window.custom = null;
        window.errors = [];
        window.onerror = function (message) { window.errors.push(String(message)); };
        window.BarkBridge = {
          receiveEvent: function (event, data) {
            window.events.push({ event: event, data: data });
            window.dispatchEvent(new CustomEvent('bark_' + event, { detail: data }));
          }
        };
        window.addEventListener('bark_onFullscreenChange', function (event) { window.custom = event.detail; });
        </script></head><body></body></html>
        """
    }

    /// A page from before the event: it takes results, and forwards events
    /// as CustomEvents nobody listens for.
    private static var pageWithoutListener: String {
        """
        <!doctype html><html><head><script>
        window.errors = [];
        window.onerror = function (message) { window.errors.push(String(message)); };
        window.answer = null;
        window.BarkBridge = {
          _callbacks: {},
          receiveResult: function (result) {
            var id = result.callbackId;
            if (this._callbacks[id]) { this._callbacks[id](result); delete this._callbacks[id]; }
          },
          receiveEvent: function (event, data) {
            window.dispatchEvent(new CustomEvent('bark_' + event, { detail: data }));
          }
        };
        window.BarkBridge._callbacks['7'] = function (result) { window.answer = result; };
        </script></head><body></body></html>
        """
    }

    private func load(_ html: String) {
        webView.loadHTMLString(html, baseURL: nil)
        XCTAssertTrue(
            waitFor("typeof window.BarkBridge === 'object'") as? Bool ?? false,
            "the page's bridge object never appeared"
        )
    }

    private func events() throws -> [[String: Any]] {
        let json = try XCTUnwrap(evaluate("JSON.stringify(window.events)") as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
    }

    /// Waits until the page has recorded `count` events.
    private func waitForEvents(count: Int) throws -> [[String: Any]] {
        let json = try XCTUnwrap(
            waitFor("(window.events.length < \(count)) ? undefined : JSON.stringify(window.events)") as? String
        )
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
    }

    /// Waits until the page expression is neither null nor undefined, then
    /// reads it as a dictionary.
    private func waitForDetail(_ expression: String) throws -> [String: Any] {
        let json = try XCTUnwrap(
            waitFor("(\(expression) === null || \(expression) === undefined) ? undefined : JSON.stringify(\(expression))") as? String
        )
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    /// Evaluates `expression` until it returns something other than
    /// `undefined` and `null`, pumping the main run loop for the web view.
    private func waitFor(_ expression: String, timeout: TimeInterval = 20) -> Any? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = evaluate(expression), !(value is NSNull) { return value }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return nil
    }

    private func evaluate(_ expression: String) -> Any? {
        var value: Any?
        var done = false
        webView.evaluateJavaScript(expression) { result, _ in
            value = result
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return value
    }
}
