import XCTest
@testable import WebBridgeKit

final class BridgeAuthorizationLifecycleTests: XCTestCase {
    private typealias Reply = (HTMLAppPermissionScope?) -> Void

    private final class Presenter: HTMLAppPermissionConsentPresenting {
        var requests: [HTMLAppPermissionConsentRequest] = []
        var replies: [String: Reply] = [:]
        var cancellations: [String] = []

        func requestConsent(_ request: HTMLAppPermissionConsentRequest, completion: @escaping Reply) {
            requests.append(request)
            replies[request.requestID] = completion
        }

        func cancelConsent(appID: String, requestID: String) {
            XCTAssertEqual(requests.first { $0.requestID == requestID }?.application.id, appID)
            cancellations.append(requestID)
            // Re-enter immediately, just like a presenter that dismisses synchronously.
            replies.removeValue(forKey: requestID)?(nil)
        }

        func takeReply() throws -> Reply {
            let request = try XCTUnwrap(requests.last)
            return try XCTUnwrap(replies.removeValue(forKey: request.requestID))
        }
    }

    private final class Handler: WebNativeAPI {
        var calls = 0
        func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
            calls += 1
            completion(["success": true])
        }
    }

    private final class Storage: HTMLAppRuntimeStorage {
        var values: [String: Data] = [:]
        func data(forKey key: String) -> Data? { values[key] }
        func set(_ data: Data?, forKey key: String) { values[key] = data }
    }

    private final class SystemPrompt: HTMLAppNativeAuthorizationProviding {
        var replies: [(HTMLAppCapabilityResult.Status) -> Void] = []
        func authorizationStatus(for capability: HTMLAppCapability) -> HTMLAppCapabilityResult.Status { .notDetermined }
        func requestAuthorization(
            for capability: HTMLAppCapability,
            completion: @escaping (HTMLAppCapabilityResult.Status) -> Void
        ) {
            replies.append(completion)
        }
    }

    private let presenter = Presenter()
    private let handler = Handler()
    private let systemPrompt = SystemPrompt()
    private let ledger = HTMLAppPermissionLedger(storage: Storage())
    private let origin = "https://\(UUID().uuidString.lowercased()).example.com"

    private func makeBridge(appID: String? = nil) -> WebJavaScriptBridge {
        let bridge = WebJavaScriptBridge(
            trustRegistry: HTMLAppTrustRegistry(storage: Storage()),
            permissionLedger: ledger,
            nativeAuthorizationProvider: systemPrompt
        )
        bridge.userGestureValidationOverride = { true }
        bridge.permissionConsentPresenter = presenter
        bridge.nativeHandlers["file"] = handler
        bridge.nativeHandlers["clipboard"] = handler
        bridge.configureManagedHTMLApp(appID: appID, documentURL: URL(string: origin + "/index.html"))
        return bridge
    }

    /// File import only uses the consent panel. iOS never requests device access.
    private func request(_ bridge: WebJavaScriptBridge, action: String = "file",
                         completion: @escaping (String) -> Void) {
        bridge.handle(body: ["action": action, "callbackId": "test"]) { result, callbackID in
            XCTAssertEqual(callbackID, "test")
            let response = result as? [String: Any]
            completion(response?["status"] as? String ?? (response?["success"] as? Bool == true ? "allowed" : "unexpected"))
        }
    }

    func testClosingLocalPageCancelsOnceEvenWhenPresenterReenters() throws {
        let bridge = makeBridge()
        var results: [String] = []
        request(bridge) { results.append($0) }
        let pending = try XCTUnwrap(presenter.requests.first)
        XCTAssertEqual(pending.application.id, "local." + origin)
        let lateReply = try XCTUnwrap(presenter.replies[pending.requestID])

        bridge.endManagedHTMLAppSession()
        bridge.endManagedHTMLAppSession()
        XCTAssertEqual(presenter.cancellations, [pending.requestID])
        XCTAssertTrue(presenter.replies.isEmpty)
        XCTAssertEqual(results, ["denied"])
        lateReply(nil)
        XCTAssertEqual(results, ["denied"])
        XCTAssertEqual(handler.calls, 0)
    }

    func testReleaseCancelsPageIdentityUsingOriginalPresenter() throws {
        var bridge: WebJavaScriptBridge? = makeBridge()
        let currentBridge = { [weak bridge] in bridge }
        bridge?.updateDeclaredIdentity(from: #"{"id":"test.page","caps":"fileImport"}"#)
        var results: [String] = []
        request(try XCTUnwrap(bridge)) { results.append($0) }
        let pending = try XCTUnwrap(presenter.requests.first)
        XCTAssertEqual(pending.application.id, "page.test.page")
        let lateReply = try XCTUnwrap(presenter.replies[pending.requestID])
        bridge?.permissionConsentPresenter = nil
        bridge = nil

        XCTAssertNil(currentBridge())
        XCTAssertEqual(presenter.cancellations, [pending.requestID])
        lateReply(.once)
        XCTAssertEqual(results, ["denied"])
        XCTAssertEqual(handler.calls, 0)
    }

    func testChangingOriginBeforeConsentRejectsThePreviousPageReply() throws {
        let bridge = makeBridge()
        var results: [String] = []
        request(bridge) { results.append($0) }
        let pending = try XCTUnwrap(presenter.requests.first)
        let lateReply = try XCTUnwrap(presenter.replies[pending.requestID])
        bridge.updateManagedHTMLAppDocumentURL(URL(string: "https://other.example.com/"))
        XCTAssertEqual(presenter.cancellations, [pending.requestID])
        lateReply(.once)
        XCTAssertEqual(results, ["denied"])
        XCTAssertEqual(handler.calls, 0)
    }

    func testChangingOriginCancelsFallbackSubjectWithUnregisteredAppID() throws {
        let bridge = makeBridge(appID: "unregistered")
        var results: [String] = []
        request(bridge) { results.append($0) }
        let pending = try XCTUnwrap(presenter.requests.first)
        XCTAssertEqual(pending.application.id, "local." + origin)
        bridge.updateManagedHTMLAppDocumentURL(URL(string: "https://next.example.com/"))
        XCTAssertEqual(presenter.cancellations, [pending.requestID])
        XCTAssertEqual(results, ["denied"])
    }

    func testNavigationCancelsAnApprovedRequestStillWaitingForPanelDismissal() throws {
        let bridge = makeBridge()
        defer { withExtendedLifetime(bridge) {} }
        var results: [String] = []
        request(bridge) { results.append($0) }
        try presenter.takeReply()(.once)
        XCTAssertTrue(results.isEmpty)
        bridge.updateManagedHTMLAppDocumentURL(URL(string: "https://next.example.com/"))
        XCTAssertEqual(results, ["denied"])

        // The next request goes through the same dismissal queue as the old one.
        let delivered = expectation(description: "only the new page can run its handler")
        request(bridge) { result in
            XCTAssertEqual(result, "allowed")
            delivered.fulfill()
        }
        try presenter.takeReply()(.once)
        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(results, ["denied"])
        XCTAssertEqual(handler.calls, 1)
    }

    func testSameOriginNavigationPreservesConsentAndIgnoresDuplicateReplies() throws {
        let bridge = makeBridge()
        defer { withExtendedLifetime(bridge) {} }
        let delivered = expectation(description: "allowed once")
        request(bridge) { result in
            XCTAssertEqual(result, "allowed")
            delivered.fulfill()
        }
        bridge.updateManagedHTMLAppDocumentURL(URL(string: origin + ":443/next"))
        XCTAssertTrue(presenter.cancellations.isEmpty)
        let reply = try presenter.takeReply()
        reply(.once)
        reply(nil)
        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(handler.calls, 1)
    }

    func testUserDenialIsFinal() throws {
        let bridge = makeBridge()
        var results: [String] = []
        request(bridge) { results.append($0) }
        let reply = try presenter.takeReply()
        reply(nil)
        reply(.once)
        bridge.endManagedHTMLAppSession()
        XCTAssertEqual(results, ["denied"])
        XCTAssertTrue(presenter.cancellations.isEmpty)
        XCTAssertEqual(handler.calls, 0)
    }

    private let appID = "com.example.managed"

    private func makeManagedBridge() throws -> WebJavaScriptBridge {
        let bridge = makeBridge(appID: appID)
        let declaration = HTMLAppActionDeclaration(
            action: .clipboard, origins: [origin], purposeId: "read-clipboard",
            purpose: "Paste a reference number", scope: .always
        )
        try bridge.trustRegistry.register(HTMLAppManifest(
            appID: appID, name: "Demo", startURL: origin + "/index.html",
            allowedOrigins: [origin], capabilities: [.clipboard], capabilitiesV2: [declaration],
            routes: ["/index.html"], cache: HTMLAppCachePolicy(strategy: .networkOnly, version: "1", persistent: false)
        ))
        return bridge
    }

    func testManagedGrantAcceptsOnlyTheFirstSystemReply() throws {
        let bridge = try makeManagedBridge()
        defer { withExtendedLifetime(bridge) {} }
        let delivered = expectation(description: "single managed reply")
        request(bridge, action: "clipboard") { result in
            XCTAssertEqual(result, "allowed")
            delivered.fulfill()
        }
        try presenter.takeReply()(.always)
        let resolve = try XCTUnwrap(systemPrompt.replies.first)
        resolve(.granted)
        resolve(.denied)
        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(handler.calls, 1)
        XCTAssertEqual(ledger.grants(for: appID).map(\.scope), [.always])
    }

    func testReleaseWhileSystemPromptIsPendingDeniesExactlyOnce() throws {
        var bridge: WebJavaScriptBridge? = try makeManagedBridge()
        let currentBridge = { [weak bridge] in bridge }
        var results: [String] = []
        request(try XCTUnwrap(bridge), action: "clipboard") { results.append($0) }
        let reply = try presenter.takeReply()
        reply(.always)
        reply(.once)
        XCTAssertEqual(systemPrompt.replies.count, 1)
        XCTAssertTrue(results.isEmpty)
        bridge = nil
        XCTAssertNil(currentBridge())
        XCTAssertEqual(results, ["denied"])

        let lateReply = try XCTUnwrap(systemPrompt.replies.first)
        lateReply(.granted)
        lateReply(.denied)
        XCTAssertEqual(results, ["denied"])
        XCTAssertTrue(ledger.grants(for: appID).isEmpty)
        XCTAssertEqual(handler.calls, 0)
    }
}
