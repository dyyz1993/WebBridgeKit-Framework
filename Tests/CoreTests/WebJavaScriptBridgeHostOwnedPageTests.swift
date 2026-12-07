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
        var status: HTMLAppCapabilityResult.Status = .granted
        init(status: HTMLAppCapabilityResult.Status = .granted) {
            self.status = status
        }
        func authorizationStatus(for capability: HTMLAppCapability) -> HTMLAppCapabilityResult.Status { status }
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

    private func makeFixture(nativeStatus: HTMLAppCapabilityResult.Status = .granted) -> Fixture {
        let storage = MemoryStorage()
        let bridge = WebJavaScriptBridge(
            trustRegistry: HTMLAppTrustRegistry(storage: storage),
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider(status: nativeStatus)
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

    // MARK: - Grant-based actions on a host-owned page

    /// The host vouches for its own page, so a consent panel would only be
    /// the host asking the user about the host: the action runs, nothing is
    /// written to the ledger, no panel is shown.
    func testHostOwnedPageRunsGrantBasedActionWithoutAskingTheUser() {
        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { true }
        fixture.bridge.isHostOwnedDocument = { _ in true }
        show(labPage, on: fixture.bridge)

        let response = call("clipboard", params: ["action": "read"], on: fixture.bridge)

        XCTAssertEqual(fixture.presenter.requestCount, 0, "a host-owned page is not asked for consent")
        XCTAssertEqual(fixture.clipboard.callCount, 1)
        XCTAssertEqual(response["success"] as? Bool, true)
    }

    func testHostOwnedPageWritesNoGrantToTheLedger() {
        let storage = MemoryStorage()
        let bridge = WebJavaScriptBridge(
            trustRegistry: HTMLAppTrustRegistry(storage: storage),
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        bridge.userGestureValidationOverride = { true }
        bridge.isHostOwnedDocument = { _ in true }
        bridge.nativeHandlers["clipboard"] = CallCountingStub()
        let presenter = ConsentPresenter()
        bridge.permissionConsentPresenter = presenter
        show(labPage, on: bridge)

        _ = call("clipboard", params: ["action": "read"], on: bridge)

        XCTAssertEqual(presenter.requestCount, 0)
        // No local-trust subject received a grant: the host's vouching is not
        // persisted as a reusable permission.
        let subject = HTMLAppPermissionSubject(
            gatewayIdentity: "local-trust",
            appID: "local.https://drel.app",
            origin: "https://drel.app"
        )
        XCTAssertNil(HTMLAppPermissionLedger(storage: storage).grant(for: subject, capability: .clipboard))
    }

    /// A page the host's closure does not vouch for gets nothing from the
    /// shortcut: with no manifest and no vouching it is stopped at the
    /// declaration gate, exactly as before this change. (The consent panel
    /// for a real third-party app is covered by the registered-manifest
    /// tests in `WebJavaScriptBridgeTests`.)
    func testPageTheClosureDoesNotVouchForGetsNoShortcut() {
        let fixture = makeFixture()
        fixture.bridge.userGestureValidationOverride = { true }
        fixture.bridge.isHostOwnedDocument = { _ in false }
        show(labPage, on: fixture.bridge)

        let response = call("clipboard", params: ["action": "read"], on: fixture.bridge)

        XCTAssertEqual(fixture.presenter.requestCount, 0, "no vouching, no declaration: nothing reaches the panel")
        XCTAssertEqual(response["status"] as? String, "denied")
        XCTAssertEqual(response["error"] as? String, Self.manifestGateMessage)
        XCTAssertEqual(fixture.clipboard.callCount, 0)
    }

    /// The host-owned shortcut sits *after* the iOS system-permission check
    /// in `authorizeIfNeeded`, so a capability the user turned off in
    /// Settings still stops with the settings prompt. That branch reads the
    /// process-wide `HTMLAppRuntimeCenter.shared.systemPermissionAdapter`,
    /// which a unit test cannot replace (it is a `let` and the real adapter
    /// reports `.notDetermined` for every capability in the test host), so
    /// the denial itself is verified on a device, not here. What this test
    /// pins is the part that is testable: a grant-based action whose system
    /// layer is not consulted runs, with no panel.
    func testHostOwnedPageDoesNotConsultTheSystemLayerForClipboard() {
        let fixture = makeFixture(nativeStatus: .denied)
        fixture.bridge.userGestureValidationOverride = { true }
        fixture.bridge.isHostOwnedDocument = { _ in true }
        show(labPage, on: fixture.bridge)
        // clipboard has no iOS system permission; the provider's status is
        // irrelevant to it, so a denied stub must not block the call.
        let response = call("clipboard", params: ["action": "read"], on: fixture.bridge)

        XCTAssertEqual(fixture.presenter.requestCount, 0)
        XCTAssertEqual(response["success"] as? Bool, true)
    }
    /// `getCapabilities` must describe what a call will do. Before this
    /// change the lab's own page reported every action as `unavailable`
    /// while the actions ran.
    func testHostOwnedPageReportsGrantBasedActionsAsGranted() {
        let fixture = makeFixture()
        fixture.bridge.isHostOwnedDocument = { _ in true }
        show(labPage, on: fixture.bridge)

        let response = call("getCapabilities", on: fixture.bridge)
        let data = response["data"] as? [String: Any]
        let actions = data?["actions"] as? [String: [String: Any]]
        XCTAssertEqual(actions?["clipboard"]?["declared"] as? Bool, true)
        XCTAssertEqual(actions?["clipboard"]?["appPermission"] as? String, "granted")
        XCTAssertEqual(actions?["sensors"]?["appPermission"] as? String, "granted")
        XCTAssertEqual(actions?["vibrate"]?["appPermission"] as? String, "notRequired")
        XCTAssertEqual(actions?["pickImage"]?["declared"] as? Bool, true)
        XCTAssertEqual(actions?["pickImage"]?["appPermission"] as? String, "granted")
        // Bluetooth has a handler and a capability, but is neither a V2
        // controlled action nor a media action by nature; a page that gates
        // its UI on this snapshot must still see it (it scanned fine on a
        // device while the snapshot stayed silent about it).
        XCTAssertEqual(actions?["bluetooth"]?["declared"] as? Bool, true)
        XCTAssertEqual(actions?["bluetooth"]?["appPermission"] as? String, "granted")
        XCTAssertEqual(actions?["bluetooth"]?["capability"] as? String, "bluetooth")
        XCTAssertEqual(fixture.presenter.requestCount, 0, "reading capabilities never asks for consent")
    }

    /// Pins the discovered action set. A capability-backed action that is
    /// registered but missing from both `HTMLAppControlledAction` and
    /// `mediaActions` is invisible to pages; this fails when one is added
    /// without being listed.
    func testHostOwnedPageReportsEveryDiscoverableAction() {
        let fixture = makeFixture()
        fixture.bridge.isHostOwnedDocument = { _ in true }
        show(labPage, on: fixture.bridge)

        let response = call("getCapabilities", on: fixture.bridge)
        let data = response["data"] as? [String: Any]
        let actions = data?["actions"] as? [String: [String: Any]]
        let expected = Set(HTMLAppControlledAction.allCases.map(\.rawValue))
            .union(HTMLAppBridgeCapabilityPolicy.mediaActions)
        XCTAssertEqual(Set((actions ?? [:]).keys), expected)
        XCTAssertEqual(expected.count, 16)
        for (action, info) in actions ?? [:] {
            XCTAssertEqual(info["supported"] as? Bool, true, action)
            XCTAssertEqual(info["requiresUserGesture"] as? Bool, true, action)
        }
    }

    func testPageWithoutVouchingStillReportsActionsAsUnavailable() {
        let fixture = makeFixture()
        fixture.bridge.isHostOwnedDocument = { _ in false }
        show(labPage, on: fixture.bridge)

        let response = call("getCapabilities", on: fixture.bridge)
        let actions = (response["data"] as? [String: Any])?["actions"] as? [String: [String: Any]]
        XCTAssertEqual(actions?["clipboard"]?["declared"] as? Bool, false)
        XCTAssertEqual(actions?["clipboard"]?["appPermission"] as? String, "unavailable")
        XCTAssertEqual(actions?["pickImage"]?["declared"] as? Bool, false)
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
