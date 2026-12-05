//
//  WebJavaScriptBridgeHostOwnedPageTests.swift
//  CoreTests
//

import XCTest
@testable import WebBridgeKit

/// A host can vouch for a page it ships itself (for example an in-app SDK
/// lab). That page has no gateway-registered signed manifest, so the
/// declaration gate would otherwise refuse every controlled action from it.
final class WebJavaScriptBridgeHostOwnedPageTests: XCTestCase {

    private final class MemoryStorage: HTMLAppRuntimeStorage {
        private var values: [String: Data] = [:]
        func data(forKey key: String) -> Data? { values[key] }
        func set(_ data: Data?, forKey key: String) { values[key] = data }
    }

    private final class NativeAuthorizationProvider: HTMLAppNativeAuthorizationProviding {
        func authorizationStatus(for capability: HTMLAppCapability) -> HTMLAppCapabilityResult.Status { .granted }
    }

    private final class ConsentPresenter: HTMLAppPermissionConsentPresenting {
        var selectedScope: HTMLAppPermissionScope?
        var requestCount = 0
        var requestedAppIDs: [String] = []
        var requestedOrigins: [String] = []

        func requestConsent(
            _ request: HTMLAppPermissionConsentRequest,
            completion: @escaping (HTMLAppPermissionScope?) -> Void
        ) {
            requestCount += 1
            requestedAppIDs.append(request.application.id)
            requestedOrigins.append(request.origin)
            completion(selectedScope)
        }

        func cancelConsent(appID: String, requestID: String) {}
    }

    private final class CallCountingStub: WebNativeAPI {
        var callCount = 0
        func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
            callCount += 1
            completion(["success": true])
        }
    }

    private struct Fixture {
        let bridge: WebJavaScriptBridge
        let presenter: ConsentPresenter
        let vibrate: CallCountingStub
        let clipboard: CallCountingStub
    }

    private static let manifestGateMessage = "应用未在签名 Manifest 中声明此操作"
    private static let gestureGateMessage = "请在应用前台通过页面交互发起此操作"

    private let labPage = URL(string: "https://drel.app/lab/v1/index.html")!
    private let otherPage = URL(string: "https://drel.app/docs/index.html")!

    /// Models a page that is not a gateway-registered app: the host sets the
    /// current document and no app identity.
    private func show(_ page: URL, on bridge: WebJavaScriptBridge) {
        bridge.configureManagedHTMLApp(appID: nil, documentURL: page)
    }

    private func makeFixture() -> Fixture {
        let storage = MemoryStorage()
        let bridge = WebJavaScriptBridge(
            trustRegistry: HTMLAppTrustRegistry(storage: storage),
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let presenter = ConsentPresenter()
        bridge.permissionConsentPresenter = presenter
        let vibrate = CallCountingStub()
        let clipboard = CallCountingStub()
        bridge.nativeHandlers["vibrate"] = vibrate
        bridge.nativeHandlers["clipboard"] = clipboard
        return Fixture(bridge: bridge, presenter: presenter, vibrate: vibrate, clipboard: clipboard)
    }

    private func call(
        _ action: String,
        params: [String: Any] = [:],
        on bridge: WebJavaScriptBridge,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [String: Any] {
        let completed = expectation(description: "\(action) completion")
        var response: [String: Any]?
        bridge.handle(body: ["action": action, "callbackId": "host-owned-\(action)", "params": params]) { result, _ in
            if let dictionary = result as? [String: Any] {
                response = dictionary
            } else if let rejected = result as? WebBridgeResponse {
                XCTFail("\(action) was rejected before authorization: code \(rejected.errorCode)", file: file, line: line)
            }
            completed.fulfill()
        }
        wait(for: [completed], timeout: 2)
        return response ?? [:]
    }

    // MARK: - Declaration-only actions

    func testHostOwnedPageRunsDeclaredOnlyActionWithoutManifest() {
        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { true }
        fixture.bridge.isHostOwnedDocument = { $0.host == "drel.app" && $0.path.hasPrefix("/lab/") }
        show(labPage, on: fixture.bridge)

        let response = call("vibrate", on: fixture.bridge)

        XCTAssertEqual(response["success"] as? Bool, true)
        XCTAssertEqual(fixture.vibrate.callCount, 1)
        XCTAssertEqual(fixture.presenter.requestCount, 0, "vibrate never asks for a grant, host-owned or not")
    }

    func testPageWithoutHostVouchingStillNeedsSignedDeclaration() {
        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { true }
        show(labPage, on: fixture.bridge)

        let response = call("vibrate", on: fixture.bridge)

        XCTAssertEqual(response["status"] as? String, "denied")
        XCTAssertEqual(response["error"] as? String, Self.manifestGateMessage)
        XCTAssertEqual(fixture.vibrate.callCount, 0)
    }

    func testVouchingForAnotherPageDoesNotApply() {
        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { true }
        fixture.bridge.isHostOwnedDocument = { $0.path.hasPrefix("/other/") }
        show(labPage, on: fixture.bridge)

        let response = call("vibrate", on: fixture.bridge)

        XCTAssertEqual(response["status"] as? String, "denied")
        XCTAssertEqual(response["error"] as? String, Self.manifestGateMessage)
        XCTAssertEqual(fixture.vibrate.callCount, 0)
    }

    // MARK: - The vouching follows the current document

    func testVouchingIsEvaluatedAgainstTheCurrentDocumentNotTheLaunchPage() {
        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { true }
        var seenDocuments: [URL] = []
        fixture.bridge.isHostOwnedDocument = { document in
            seenDocuments.append(document)
            return document.path.hasPrefix("/lab/")
        }
        show(labPage, on: fixture.bridge)
        XCTAssertEqual(call("vibrate", on: fixture.bridge)["success"] as? Bool, true)

        // The page navigates within the same origin: this is what every web
        // container reports through updateManagedHTMLAppDocumentURL.
        fixture.bridge.updateManagedHTMLAppDocumentURL(otherPage)
        let response = call("vibrate", on: fixture.bridge)

        XCTAssertEqual(response["status"] as? String, "denied")
        XCTAssertEqual(response["error"] as? String, Self.manifestGateMessage)
        XCTAssertEqual(fixture.vibrate.callCount, 1, "the second call must not run the handler")
        XCTAssertEqual(seenDocuments, [labPage, otherPage])
    }

    // MARK: - Nothing else is relaxed

    func testHostOwnedPageStillNeedsUserGesture() {
        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { false }
        fixture.bridge.isHostOwnedDocument = { _ in true }
        show(labPage, on: fixture.bridge)

        let vibrate = call("vibrate", on: fixture.bridge)
        let clipboard = call("clipboard", params: ["action": "read"], on: fixture.bridge)

        XCTAssertEqual(vibrate["error"] as? String, Self.gestureGateMessage)
        XCTAssertEqual(clipboard["error"] as? String, Self.gestureGateMessage)
        XCTAssertEqual(fixture.vibrate.callCount, 0)
        XCTAssertEqual(fixture.clipboard.callCount, 0)
        XCTAssertEqual(fixture.presenter.requestCount, 0, "a programmatic call must not summon the consent panel")
    }

    func testHostOwnedPageGrantBasedActionStillAsksTheUser() {
        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { true }
        fixture.bridge.isHostOwnedDocument = { _ in true }
        show(labPage, on: fixture.bridge)
        fixture.presenter.selectedScope = nil

        let response = call("clipboard", params: ["action": "read"], on: fixture.bridge)

        XCTAssertEqual(fixture.presenter.requestCount, 1, "the host vouching is not a grant")
        XCTAssertEqual(fixture.presenter.requestedAppIDs, ["local.https://drel.app"])
        XCTAssertEqual(fixture.presenter.requestedOrigins, ["https://drel.app"])
        XCTAssertEqual(response["status"] as? String, "denied")
        XCTAssertEqual(response["error"] as? String, "用户已取消授权")
        XCTAssertEqual(fixture.clipboard.callCount, 0)
    }

    func testHostOwnedPageIsStillSubjectToHostActionAllowlist() {
        let previousAllowlist = WebBridgeHostCapabilityPolicy.nativeActionAllowlist
        WebBridgeHostCapabilityPolicy.nativeActionAllowlist = ["clipboard"]
        defer { WebBridgeHostCapabilityPolicy.nativeActionAllowlist = previousAllowlist }

        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { true }
        fixture.bridge.isHostOwnedDocument = { _ in true }
        show(labPage, on: fixture.bridge)

        let completed = expectation(description: "host policy blocks vibrate")
        fixture.bridge.handle(body: ["action": "vibrate", "callbackId": "allowlisted-out"]) { result, _ in
            XCTAssertEqual((result as? WebBridgeResponse)?.errorCode, 403)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(fixture.vibrate.callCount, 0)
    }

    // MARK: - Pool reuse

    func testRecycledBridgeDropsHostVouching() {
        let pool = WebBridgePool.shared
        // Drain any pre-warmed bridge so the one under test is the one recycled.
        _ = pool.acquireBridge()
        let bridge = WebJavaScriptBridge()
        bridge.isHostOwnedDocument = { _ in true }

        pool.recycleBridge(bridge)
        let reused = pool.acquireBridge()

        XCTAssertTrue(reused === bridge)
        XCTAssertNil(reused.isHostOwnedDocument)
    }
}
