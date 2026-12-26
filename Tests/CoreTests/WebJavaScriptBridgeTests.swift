//
//  WebJavaScriptBridgeTests.swift
//  CoreTests
//

import XCTest
import CryptoKit
@testable import WebBridgeKit

final class WebJavaScriptBridgeTests: XCTestCase {

    private final class MemoryStorage: HTMLAppRuntimeStorage {
        private var values: [String: Data] = [:]
        func data(forKey key: String) -> Data? { values[key] }
        func set(_ data: Data?, forKey key: String) { values[key] = data }
    }

    private final class NativeAuthorizationProvider: HTMLAppNativeAuthorizationProviding {
        var status: HTMLAppCapabilityResult.Status = .granted
        func authorizationStatus(for capability: HTMLAppCapability) -> HTMLAppCapabilityResult.Status { status }
        func requestAuthorization(
            for capability: HTMLAppCapability,
            completion: @escaping (HTMLAppCapabilityResult.Status) -> Void
        ) {
            completion(status)
        }
    }

    private final class ConsentPresenter: HTMLAppPermissionConsentPresenting {
        var selectedScope: HTMLAppPermissionScope?
        var requestCount = 0
        var requestedAppIDs: [String] = []
        var pending: [String: (HTMLAppPermissionScope?) -> Void] = [:]
        var completesImmediately = true
        func requestConsent(
            _ request: HTMLAppPermissionConsentRequest,
            completion: @escaping (HTMLAppPermissionScope?) -> Void
        ) {
            requestCount += 1
            requestedAppIDs.append(request.application.id)
            if completesImmediately {
                completion(selectedScope)
            } else {
                pending[request.requestID] = completion
            }
        }

        func cancelConsent(appID: String, requestID: String) {
            pending.removeValue(forKey: requestID)?(nil)
        }
    }

    private final class ShareResultStub: WebNativeAPI {
        func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
            completion(["success": true])
        }
    }

    private final class CallCountingStub: WebNativeAPI {
        var callCount = 0
        func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
            callCount += 1
            completion(["success": true])
        }
    }

    private final class RevocationAwareHandler: WebNativeAPI, HTMLAppCapabilityRevocationHandling {
        let revoked: XCTestExpectation

        init(revoked: XCTestExpectation) {
            self.revoked = revoked
        }

        func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
            completion(["success": true])
        }

        func htmlAppCapabilityDidRevoke() {
            revoked.fulfill()
        }
    }

    private var bridge: WebJavaScriptBridge!

    private func registerV2Manifest(
        in registry: HTMLAppTrustRegistry,
        action: HTMLAppControlledAction = .share,
        origins: [String] = ["https://bridge.example.com"],
        scope: HTMLAppPermissionScope = .appSession
    ) throws -> HTMLAppManifest {
        let manifest = HTMLAppManifest(
            appID: "com.example.v2",
            name: "V2 Demo",
            startURL: "https://bridge.example.com/index.html",
            allowedOrigins: ["https://bridge.example.com"],
            capabilities: [.share],
            capabilitiesV2: [
                HTMLAppActionDeclaration(
                    action: action,
                    origins: origins,
                    purposeId: "v2-purpose",
                    purpose: "Share the selected report",
                    scope: scope
                )
            ],
            routes: ["/index.html"],
            cache: HTMLAppCachePolicy(strategy: .networkOnly, version: "1", persistent: false)
        )
        try registry.register(manifest)
        return manifest
    }

    override func setUp() {
        super.setUp()
        bridge = WebJavaScriptBridge()
    }

    override func tearDown() {
        bridge = nil
        super.tearDown()
    }

    func testCapabilityQueryIsReadOnlyAndTracksDeclarationAndRevocation() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry, action: .sensors, scope: .always)
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let provider = NativeAuthorizationProvider()
        let managedBridge = WebJavaScriptBridge(trustRegistry: registry, permissionLedger: ledger,
                                               nativeAuthorizationProvider: provider)
        let presenter = ConsentPresenter()
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.configureManagedHTMLApp(appID: manifest.appID, documentURL: URL(string: manifest.startURL))
        let subject = HTMLAppPermissionSubject(gatewayIdentity: "test-gateway", appID: manifest.appID,
                                               origin: "https://bridge.example.com")
        func snapshot() throws -> [String: Any] {
            var answer: [String: Any]?
            managedBridge.handle(body: ["action": "getCapabilities", "callbackId": "query"]) { result, callback in
                XCTAssertEqual(callback, "query")
                answer = result as? [String: Any]
            }
            let data = try XCTUnwrap(answer?["data"] as? [String: Any])
            XCTAssertEqual(data["schemaVersion"] as? String, "1")
            return try XCTUnwrap(data["actions"] as? [String: Any])
        }
        let before = try XCTUnwrap(try snapshot()["sensors"] as? [String: Any])
        XCTAssertEqual(before["declared"] as? Bool, true)
        XCTAssertEqual(before["appPermission"] as? String, "notDetermined")
        XCTAssertEqual(before["systemPermission"] as? String, "notRequired")
        let unlisted = try XCTUnwrap(try snapshot()["audioLevel"] as? [String: Any])
        XCTAssertEqual(unlisted["declared"] as? Bool, false)
        ledger.grant(subject: subject, capability: .motion, scope: .always, actionIdentity: "v2-purpose")
        let granted = try XCTUnwrap(try snapshot()["sensors"] as? [String: Any])
        XCTAssertEqual(granted["appPermission"] as? String, "granted")
        ledger.revoke(subject: subject, capability: .motion)
        let revoked = try XCTUnwrap(try snapshot()["sensors"] as? [String: Any])
        XCTAssertEqual(revoked["appPermission"] as? String, "notDetermined")
        XCTAssertEqual(presenter.requestCount, 0)
    }

    func testCapabilityQueryNeverGrantsAnotherOrigin() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry, action: .audioLevel, scope: .always)
        let managedBridge = WebJavaScriptBridge(trustRegistry: registry,
                                               permissionLedger: HTMLAppPermissionLedger(storage: storage),
                                               nativeAuthorizationProvider: NativeAuthorizationProvider())
        managedBridge.configureManagedHTMLApp(appID: manifest.appID, documentURL: URL(string: "https://other.example/index.html"))
        managedBridge.handle(body: ["action": "getCapabilities"]) { result, _ in
            let data = (result as? [String: Any])?["data"] as? [String: Any]
            let actions = data?["actions"] as? [String: Any]
            let audio = actions?["audioLevel"] as? [String: Any]
            XCTAssertEqual(audio?["declared"] as? Bool, false)
            XCTAssertEqual(audio?["appPermission"] as? String, "unavailable")
        }
    }

    func testCapabilityQuerySeparatesHostAndSystemPermission() throws {
        let previous = WebBridgeHostCapabilityPolicy.nativeActionAllowlist
        defer { WebBridgeHostCapabilityPolicy.nativeActionAllowlist = previous }
        WebBridgeHostCapabilityPolicy.nativeActionAllowlist = ["getCapabilities", "audioLevel"]
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry, action: .audioLevel, scope: .always)
        let provider = NativeAuthorizationProvider()
        provider.status = .denied
        let managedBridge = WebJavaScriptBridge(trustRegistry: registry,
                                               permissionLedger: HTMLAppPermissionLedger(storage: storage),
                                               nativeAuthorizationProvider: provider)
        managedBridge.configureManagedHTMLApp(appID: manifest.appID, documentURL: URL(string: manifest.startURL))
        managedBridge.handle(body: ["action": "getCapabilities"]) { result, _ in
            let data = (result as? [String: Any])?["data"] as? [String: Any]
            let actions = data?["actions"] as? [String: Any]
            let audio = actions?["audioLevel"] as? [String: Any]
            let sensors = actions?["sensors"] as? [String: Any]
            XCTAssertEqual(audio?["supported"] as? Bool, true)
            XCTAssertEqual(audio?["declared"] as? Bool, true)
            XCTAssertEqual(audio?["appPermission"] as? String, "notDetermined")
            XCTAssertEqual(audio?["systemPermission"] as? String, "denied")
            XCTAssertEqual(sensors?["supported"] as? Bool, false)
        }
    }

    func testOfflineCapabilityQueryMapsOnlyMatchingInstalledEntrypoint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let entryBytes = Data("<html></html>".utf8)
        let otherBytes = Data("<html>second</html>".utf8)
        let otherDigest = SHA256.hash(data: otherBytes).map { String(format: "%02x", $0) }.joined()
        let descriptor = HTMLAppOfflinePackageManifest(appID: "com.example.offline-query", version: "7",
            entrypoint: "index.html", files: [
                HTMLAppOfflinePackageFile(path: "index.html", url: "https://bridge.example.com/index.html",
                    sha256: HTMLAppOfflinePackageLocator.sha256(entryBytes),
                    size: Int64(entryBytes.count), mimeType: "text/html"),
                HTMLAppOfflinePackageFile(path: "other.html",
                    url: "https://bridge.example.com/other.html", sha256: otherDigest,
                    size: Int64(otherBytes.count), mimeType: "text/html")
            ])
        let descriptorBytes = try JSONEncoder().encode(descriptor)
        let digest = SHA256.hash(data: descriptorBytes).map { String(format: "%02x", $0) }.joined()
        let manifest = HTMLAppManifest(
            appID: "com.example.offline-query", name: "Offline",
            startURL: "https://bridge.example.com/index.html",
            allowedOrigins: ["https://bridge.example.com"], capabilities: [.share],
            capabilitiesV2: [HTMLAppActionDeclaration(action: .sensors,
                origins: ["https://bridge.example.com"], purposeId: "motion", purpose: "Move", scope: .always)],
            routes: ["/index.html", "/other.html"], cache: HTMLAppCachePolicy(strategy: .manifest, version: "7", persistent: true,
                resourceManifestURL: "https://bridge.example.com/manifest.json", resourceManifestSHA256: digest))
        try registry.register(manifest)
        let stableID = SHA256.hash(data: Data(manifest.appID.utf8)).map { String(format: "%02x", $0) }.joined()
        let appDir = root.appendingPathComponent(stableID)
        let dir = appDir.appendingPathComponent("versions/test-v7")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let entrypoint = dir.appendingPathComponent("index.html")
        try entryBytes.write(to: entrypoint)
        let package = InstalledHTMLAppPackage(appID: manifest.appID, version: "7", entrypoint: "index.html",
            directoryName: "test-v7", resourceManifestSHA256: digest, installedAt: Date())
        let encoded = try JSONEncoder().encode(package)
        try encoded.write(to: appDir.appendingPathComponent("current.json"))
        try encoded.write(to: appDir.appendingPathComponent("installed.json"))
        // Legacy installs retain the digest-pinned package.json, but have no
        // verified descriptor for authorizing additional documents.
        try descriptorBytes.write(to: dir.appendingPathComponent("package.json"))
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let bridge = WebJavaScriptBridge(trustRegistry: registry, permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider(),
            offlinePackageLocator: HTMLAppOfflinePackageLocator(packagesRoot: root))
        bridge.configureManagedHTMLApp(appID: manifest.appID, documentURL: URL(string: manifest.startURL))
        func isDeclared() -> Bool? {
            var value: Bool?
            bridge.handle(body: ["action": "getCapabilities"]) { result, _ in
                let data = (result as? [String: Any])?["data"] as? [String: Any]
                let actions = data?["actions"] as? [String: Any]
                value = (actions?["sensors"] as? [String: Any])?["declared"] as? Bool
            }
            return value
        }
        bridge.updateManagedHTMLAppDocumentURL(entrypoint)
        XCTAssertEqual(isDeclared(), true)
        let subject = HTMLAppPermissionSubject(gatewayIdentity: "test-gateway", appID: manifest.appID,
                                               origin: "https://bridge.example.com")
        ledger.grant(subject: subject, capability: .motion, scope: .always, actionIdentity: "motion")
        bridge.userGestureValidationOverride = { true }
        bridge.nativeHandlers["sensors"] = CallCountingStub()
        let executed = expectation(description: "offline declared action executes")
        bridge.handle(body: ["action": "sensors", "params": [:]]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            executed.fulfill()
        }
        wait(for: [executed], timeout: 3)
        let other = dir.appendingPathComponent("other.html")
        try otherBytes.write(to: other)
        bridge.updateManagedHTMLAppDocumentURL(other)
        XCTAssertEqual(isDeclared(), false) // legacy package lacks verified descriptor
        try descriptorBytes.write(to: dir.appendingPathComponent(HTMLAppOfflinePackageLocator.resourceDescriptorFilename))
        XCTAssertEqual(isDeclared(), true)
        try Data("tampered".utf8).write(to: other)
        XCTAssertEqual(isDeclared(), false)
        bridge.updateManagedHTMLAppDocumentURL(entrypoint)
        let wrongPackage = InstalledHTMLAppPackage(appID: manifest.appID, version: "8", entrypoint: "index.html",
            directoryName: "test-v7", resourceManifestSHA256: digest, installedAt: package.installedAt)
        let wrongVersion = try JSONEncoder().encode(wrongPackage)
        try wrongVersion.write(to: appDir.appendingPathComponent("installed.json"))
        try wrongVersion.write(to: appDir.appendingPathComponent("current.json"))
        XCTAssertEqual(isDeclared(), false)
    }

    // MARK: - Initialization

    func testInitializationRegistersHandlerFactories() {
        XCTAssertTrue(bridge.nativeHandlers.isEmpty, "Handlers should be lazy-loaded and empty after initialization")
        XCTAssertNotNil(bridge.getHandler(for: "share"), "Factory should create handler for known action")
    }

    func testGetHandlerReturnsHandlerForRegisteredAction() {
        let handler = bridge.getHandler(for: "share")
        XCTAssertNotNil(handler)
    }

    func testGetHandlerReturnsNilForUnknownAction() {
        let handler = bridge.getHandler(for: "nonexistent_action_xyz")
        XCTAssertNil(handler)
    }

    func testFullscreenFactoryIsRegistered() {
        XCTAssertTrue(bridge.getHandler(for: "fullscreen") is WebFullscreenHandler)
    }

    func testGetHandlerCreatesSameInstanceOnSecondCall() {
        let first = bridge.getHandler(for: "share")
        let second = bridge.getHandler(for: "share")
        XCTAssertTrue((first as AnyObject) === (second as AnyObject), "Lazy loading should return the same instance")
    }

    func testHostActionAllowlistRejectsUnlistedNativeActionBeforeHandler() {
        let previousAllowlist = WebBridgeHostCapabilityPolicy.nativeActionAllowlist
        WebBridgeHostCapabilityPolicy.nativeActionAllowlist = ["share", "haptic", "vibrate"]
        defer { WebBridgeHostCapabilityPolicy.nativeActionAllowlist = previousAllowlist }
        let cameraStub = CallCountingStub()
        bridge.nativeHandlers["camera"] = cameraStub

        let completed = expectation(description: "host policy blocks camera")
        bridge.handle(body: ["action": "camera", "callbackId": "host-policy-camera"]) { result, _ in
            let response = result as? WebBridgeResponse
            XCTAssertEqual(response?.errorCode, 403)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
        XCTAssertEqual(cameraStub.callCount, 0)
    }

    func testGetHandlerForMultipleActions() {
        XCTAssertNotNil(bridge.getHandler(for: "getLocation"))
        XCTAssertNotNil(bridge.getHandler(for: "getSystemInfo"))
        XCTAssertNotNil(bridge.getHandler(for: "haptic"))
        XCTAssertNotNil(bridge.getHandler(for: "clipboard"))
    }

    func testManagedPWARevocationStopsActiveCapabilityHandler() {
        let ledger = HTMLAppPermissionLedger(storage: MemoryStorage())
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: HTMLAppTrustRegistry(storage: MemoryStorage()),
            permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let appID = "com.example.bridge"
        let origin = "https://bridge.example.com"
        managedBridge.configureManagedHTMLApp(
            appID: appID,
            documentURL: URL(string: "\(origin)/index.html")
        )
        let stopped = expectation(description: "active capability stopped")
        managedBridge.nativeHandlers["bluetooth"] = RevocationAwareHandler(revoked: stopped)
        ledger.grant(appID: appID, origin: origin, capability: .bluetooth, scope: .appSession)

        ledger.revoke(appID: appID, origin: origin, capability: .bluetooth)

        wait(for: [stopped], timeout: 1)
    }

    // MARK: - Send Error to JS

    func testSendErrorToJSDoesNotCrashWithoutWebView() {
        bridge.sendErrorToJS("test error", callbackId: "cb-1")
    }

    func testSendResultToJSWithDictionary() {
        let result: [String: Any] = ["success": true, "data": "test"]
        bridge.sendResultToJS(result, callbackId: "cb-2")
    }

    func testSendResultToJSWithNilCallbackId() {
        let result: [String: Any] = ["success": true]
        bridge.sendResultToJS(result, callbackId: nil)
    }

    // MARK: - Send Event to JS

    func testSendEventToJSDoesNotCrashWithoutWebView() {
        bridge.sendEventToJS(event: "testEvent", data: "testData")
    }

    func testSendEventToJSWithDictionaryData() {
        bridge.sendEventToJS(event: "pageLoaded", data: ["url": "https://example.com"])
    }

    // MARK: - setWebView

    func testSetWebViewDoesNotCrash() {
        let config = WKWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        bridge.setWebView(webView)
    }

    // MARK: - Callback ID

    func testCurrentCallbackIdInitiallyNil() {
        XCTAssertNil(bridge.currentCallbackId)
    }

    func testProtectedActionIsDeniedForUnmanagedPage() {
        let completed = expectation(description: "bridge completion")
        bridge.handle(body: [
            "action": "clipboard",
            "callbackId": "unmanaged-1",
            "params": ["action": "read"]
        ]) { result, _ in
            let response = result as? [String: Any]
            XCTAssertEqual(response?["success"] as? Bool, false)
            XCTAssertEqual(response?["code"] as? String, "PWA_CAPABILITY_DENIED")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
    }

    func testControlledActionRequiresExactSignedDeclaration() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let legacyManifest = HTMLAppManifest(
            appID: "com.example.v2",
            name: "Legacy Only",
            startURL: "https://bridge.example.com/index.html",
            allowedOrigins: ["https://bridge.example.com"],
            capabilities: [.share],
            routes: ["/index.html"],
            cache: HTMLAppCachePolicy(strategy: .networkOnly, version: "1", persistent: false)
        )
        try registry.register(legacyManifest)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        managedBridge.configureManagedHTMLApp(
            appID: legacyManifest.appID,
            documentURL: URL(string: legacyManifest.startURL)
        )

        let completed = expectation(description: "legacy capability denied")
        managedBridge.handle(body: [
            "action": "share",
            "callbackId": "v2-missing",
            "params": ["text": "hello", "url": "https://example.com"]
        ]) { result, _ in
            let response = result as? [String: Any]
            XCTAssertEqual(response?["status"] as? String, "denied")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
    }

    func testDeclaredShareRunsAfterGestureWithoutReusableConsentGrant() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry)
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let presenter = ConsentPresenter()
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.userGestureValidationOverride = { true }
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )

        managedBridge.nativeHandlers["share"] = ShareResultStub()

        let completed = expectation(description: "v2 action allowed")
        managedBridge.handle(body: [
            "action": "share",
            "callbackId": "v2-share",
            "params": [
                "text": "runtime reason",
                "url": "https://example.com",
            ]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)

        XCTAssertEqual(presenter.requestCount, 0)
        let origin = try XCTUnwrap(HTMLAppOrigin.canonicalOrigin(forDocumentURL: URL(string: manifest.startURL)!))
        let subject = HTMLAppPermissionSubject(
            gatewayIdentity: "test-gateway",
            appID: manifest.appID,
            origin: origin
        )
        XCTAssertNil(ledger.grant(for: subject, capability: .share, actionIdentity: "v2-purpose"))
    }

    func testDeclaredFullscreenRunsAfterGestureWithoutPrivacyConsentOrReusableGrant() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry, action: .fullscreen)
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let presenter = ConsentPresenter()
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.userGestureValidationOverride = { true }
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )
        managedBridge.nativeHandlers["fullscreen"] = ShareResultStub()

        let completed = expectation(description: "declared fullscreen action allowed")
        managedBridge.handle(body: [
            "action": "fullscreen",
            "callbackId": "v2-fullscreen",
            "params": ["enabled": true]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)

        XCTAssertEqual(presenter.requestCount, 0)
        let origin = try XCTUnwrap(HTMLAppOrigin.canonicalOrigin(forDocumentURL: URL(string: manifest.startURL)!))
        let subject = HTMLAppPermissionSubject(
            gatewayIdentity: "test-gateway",
            appID: manifest.appID,
            origin: origin
        )
        XCTAssertNil(ledger.grant(for: subject, capability: .displayStatus, actionIdentity: "v2-purpose"))
    }

    func testControlledActionNeedsForegroundUserGesture() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry)
        let presenter = ConsentPresenter()
        presenter.selectedScope = .always
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.configureManagedHTMLApp(appID: manifest.appID, documentURL: URL(string: manifest.startURL))

        let completed = expectation(description: "gestureless action denied")
        managedBridge.handle(body: ["action": "share", "callbackId": "no-gesture"]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["status"] as? String, "denied")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
        XCTAssertEqual(presenter.requestCount, 0)
    }

    func testGrantBasedSensorCannotSummonConsentWithoutUserGesture() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry, action: .sensors, scope: .always)
        let presenter = ConsentPresenter()
        presenter.selectedScope = .always
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.configureManagedHTMLApp(appID: manifest.appID, documentURL: URL(string: manifest.startURL))

        let completed = expectation(description: "gestureless sensor grant denied")
        managedBridge.handle(body: [
            "action": "sensors",
            "callbackId": "no-gesture-sensors",
            "params": ["action": "startAccelerometer", "interval": 0.033]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["status"] as? String, "denied")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
        XCTAssertEqual(presenter.requestCount, 0)
    }

    func testMicrophoneRequiresGestureAndSignedDeclaration() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry, action: .audioLevel, scope: .always)
        let presenter = ConsentPresenter()
        presenter.selectedScope = .always
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.configureManagedHTMLApp(appID: manifest.appID, documentURL: URL(string: manifest.startURL))
        let handler = CallCountingStub()
        managedBridge.nativeHandlers["audioLevel"] = handler
        managedBridge.userGestureValidationOverride = { false }
        let denied = expectation(description: "gestureless microphone denied")
        managedBridge.handle(body: ["action": "audioLevel", "params": ["action": "start"]]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["status"] as? String, "denied")
            denied.fulfill()
        }
        wait(for: [denied], timeout: 1)
        XCTAssertEqual(presenter.requestCount, 0)
        XCTAssertEqual(handler.callCount, 0)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.controlledAction(for: "audioLevel"), .audioLevel)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(for: .audioLevel), .microphone)
        XCTAssertTrue(HTMLAppBridgeCapabilityPolicy.isGrantBasedAction(.audioLevel))
    }

    func testEndingSessionStopsAudioEvenForPersistentGrant() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerV2Manifest(in: registry, action: .audioLevel, scope: .always)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        managedBridge.configureManagedHTMLApp(appID: manifest.appID, documentURL: URL(string: manifest.startURL))
        let stopped = expectation(description: "session end stops audio")
        managedBridge.nativeHandlers["audioLevel"] = RevocationAwareHandler(revoked: stopped)
        managedBridge.endManagedHTMLAppSession()
        wait(for: [stopped], timeout: 1)
        managedBridge.nativeHandlers.removeValue(forKey: "audioLevel")
    }

    func testAudioStopBypassesGestureAndDeclaration() throws {
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: HTMLAppTrustRegistry(storage: MemoryStorage()),
            permissionLedger: HTMLAppPermissionLedger(storage: MemoryStorage()),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let handler = CallCountingStub()
        managedBridge.nativeHandlers["audioLevel"] = handler
        managedBridge.userGestureValidationOverride = { false }
        let stopped = expectation(description: "audio stop runs without a new grant")
        managedBridge.handle(body: [
            "action": "audioLevel",
            "callbackId": "audio-stop",
            "params": ["action": "stop"]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 1)
        XCTAssertEqual(handler.callCount, 1)
    }

    func testControlledActionsDoNotShareCapabilityGrantIdentity() throws {
        let ledger = HTMLAppPermissionLedger(storage: MemoryStorage())
        let subject = HTMLAppPermissionSubject(
            gatewayIdentity: "gateway-a",
            appID: "com.example.v2",
            origin: "https://bridge.example.com"
        )
        ledger.grant(subject: subject, capability: .displayStatus, scope: .always, actionIdentity: "haptic-purpose")

        XCTAssertNotNil(ledger.grant(for: subject, capability: .displayStatus, actionIdentity: "haptic-purpose"))
        XCTAssertNil(ledger.grant(for: subject, capability: .displayStatus, actionIdentity: "vibrate-purpose"))
        XCTAssertNil(ledger.grant(for: subject, capability: .displayStatus))
    }

    func testRemovingV2DeclarationPrunesActionGrantEvenWhenLegacyCapabilityRemains() throws {
        let ledger = HTMLAppPermissionLedger(storage: MemoryStorage())
        let origin = "https://bridge.example.com"
        let subject = HTMLAppPermissionSubject(gatewayIdentity: "gateway-a", appID: "com.example.v2", origin: origin)
        ledger.grant(subject: subject, capability: .share, scope: .always, actionIdentity: "v2-purpose")
        let updatedManifest = HTMLAppManifest(
            appID: "com.example.v2",
            name: "Updated",
            startURL: "\(origin)/index.html",
            allowedOrigins: [origin],
            capabilities: [.share],
            capabilitiesV2: [],
            routes: ["/index.html"],
            cache: HTMLAppCachePolicy(strategy: .networkOnly, version: "2", persistent: false)
        )

        ledger.syncGrants(with: updatedManifest, gatewayIdentity: subject.gatewayIdentity, origin: origin)

        XCTAssertNil(ledger.grant(for: subject, capability: .share, actionIdentity: "v2-purpose"))
        XCTAssertTrue(ledger.grants(for: subject).isEmpty)
    }

    func testDeclaredClipboardUsesActionIdentityAndReusableGrant() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let manifest = try registerV2Manifest(
            in: registry,
            action: .clipboard,
            scope: .always
        )
        let presenter = ConsentPresenter()
        presenter.selectedScope = .always
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.userGestureValidationOverride = { true }
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )
        managedBridge.nativeHandlers["clipboard"] = ShareResultStub()

        let first = expectation(description: "first clipboard request prompts")
        managedBridge.handle(body: [
            "action": "clipboard",
            "callbackId": "clipboard-1",
            "params": ["action": "read"]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            first.fulfill()
        }
        wait(for: [first], timeout: 1)

        let second = expectation(description: "second clipboard request uses the grant")
        managedBridge.handle(body: [
            "action": "clipboard",
            "callbackId": "clipboard-2",
            "params": ["action": "read"]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            second.fulfill()
        }
        wait(for: [second], timeout: 1)
        XCTAssertEqual(presenter.requestCount, 1)

        let origin = try XCTUnwrap(HTMLAppOrigin.canonicalOrigin(forDocumentURL: URL(string: manifest.startURL)!))
        let subject = HTMLAppPermissionSubject(
            gatewayIdentity: "test-gateway",
            appID: manifest.appID,
            origin: origin
        )
        XCTAssertNotNil(ledger.grant(for: subject, capability: .clipboard, actionIdentity: "v2-purpose"))
    }

    func testLocationWithoutSignedDeclarationIsDeniedEvenWithLegacyCapability() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let manifest = HTMLAppManifest(
            appID: "com.example.v2",
            name: "Legacy location",
            startURL: "https://bridge.example.com/index.html",
            allowedOrigins: ["https://bridge.example.com"],
            capabilities: [.location],
            routes: ["/index.html"],
            cache: HTMLAppCachePolicy(strategy: .networkOnly, version: "1", persistent: false)
        )
        try registry.register(manifest)
        let presenter = ConsentPresenter()
        presenter.selectedScope = .always
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )
        managedBridge.nativeHandlers["getLocation"] = ShareResultStub()

        let completed = expectation(description: "undeclared location denied")
        managedBridge.handle(body: [
            "action": "getLocation",
            "callbackId": "location-denied"
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["status"] as? String, "denied")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
        XCTAssertEqual(presenter.requestCount, 0)
    }

    func testManagedPWAConsentCanBeCancelledBeforeHandlerRuns() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let manifest = HTMLAppManifest(
            appID: "com.example.bridge",
            name: "Bridge Demo",
            startURL: "https://bridge.example.com/index.html",
            allowedOrigins: ["https://bridge.example.com"],
            capabilities: [.clipboard],
            capabilitiesV2: [Self.clipboardDeclaration],
            routes: ["/index.html"],
            cache: HTMLAppCachePolicy(strategy: .networkOnly, version: "1", persistent: false)
        )
        try registry.register(manifest)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let presenter = ConsentPresenter()
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.userGestureValidationOverride = { true }
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )

        let completed = expectation(description: "bridge completion")
        managedBridge.handle(body: [
            "action": "clipboard",
            "callbackId": "managed-cancel-1",
            "params": ["action": "read", "reason": "Paste a reference number"]
        ]) { result, _ in
            let response = result as? [String: Any]
            XCTAssertEqual(response?["status"] as? String, "denied")
            XCTAssertEqual(presenter.requestCount, 1)
            XCTAssertTrue(ledger.grants(for: manifest.appID).isEmpty)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
    }

    func testManagedPWAAlwaysGrantPersistsAndSkipsRepeatedConsent() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let manifest = HTMLAppManifest(
            appID: "com.example.bridge",
            name: "Bridge Demo",
            startURL: "https://bridge.example.com/index.html",
            allowedOrigins: ["https://bridge.example.com"],
            capabilities: [.clipboard],
            capabilitiesV2: [Self.clipboardDeclaration],
            routes: ["/index.html"],
            cache: HTMLAppCachePolicy(strategy: .networkOnly, version: "1", persistent: false)
        )
        try registry.register(manifest)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let presenter = ConsentPresenter()
        presenter.selectedScope = .always
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.userGestureValidationOverride = { true }
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )

        let first = expectation(description: "first bridge completion")
        managedBridge.handle(body: [
            "action": "clipboard",
            "callbackId": "managed-allow-1",
            "params": ["action": "read", "reason": "Paste a reference number"]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            first.fulfill()
        }
        wait(for: [first], timeout: 1)

        let documentURL = try XCTUnwrap(URL(string: manifest.startURL))
        let origin = try XCTUnwrap(HTMLAppOrigin.canonicalOrigin(forDocumentURL: documentURL))
        XCTAssertEqual(ledger.grants(for: manifest.appID).first { $0.capability == .clipboard }?.scope, .always)

        let second = expectation(description: "second bridge completion")
        managedBridge.handle(body: [
            "action": "clipboard",
            "callbackId": "managed-allow-2",
            "params": ["action": "read"]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            second.fulfill()
        }
        wait(for: [second], timeout: 1)
        XCTAssertEqual(presenter.requestCount, 1)
        XCTAssertEqual(presenter.requestedAppIDs, [manifest.appID])
    }

    func testManagedPWACancelledConsentDoesNotLeaveGatewayRequestReusable() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerClipboardManifest(in: registry)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let presenter = ConsentPresenter()
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.userGestureValidationOverride = { true }
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )

        let cancelled = expectation(description: "cancelled request")
        managedBridge.handle(body: [
            "action": "clipboard",
            "callbackId": "same-js-callback",
            "params": ["action": "read"]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["status"] as? String, "denied")
            cancelled.fulfill()
        }
        wait(for: [cancelled], timeout: 1)

        presenter.selectedScope = .always
        let allowed = expectation(description: "new request allowed")
        managedBridge.handle(body: [
            "action": "clipboard",
            "callbackId": "same-js-callback",
            "params": ["action": "read"]
        ]) { result, _ in
            XCTAssertEqual((result as? [String: Any])?["success"] as? Bool, true)
            allowed.fulfill()
        }
        wait(for: [allowed], timeout: 1)
        XCTAssertEqual(presenter.requestCount, 2)
    }

    func testEndingManagedPWASessionCancelsPendingAuthorizationExactlyOnce() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerClipboardManifest(in: registry)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: HTMLAppPermissionLedger(storage: storage),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let presenter = ConsentPresenter()
        presenter.completesImmediately = false
        managedBridge.permissionConsentPresenter = presenter
        managedBridge.userGestureValidationOverride = { true }
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )

        let completed = expectation(description: "pending request cancelled")
        completed.expectedFulfillmentCount = 1
        var completionCount = 0
        managedBridge.handle(body: [
            "action": "clipboard",
            "callbackId": "pending-1",
            "params": ["action": "read"]
        ]) { result, _ in
            completionCount += 1
            XCTAssertEqual((result as? [String: Any])?["status"] as? String, "denied")
            completed.fulfill()
        }

        XCTAssertEqual(presenter.pending.count, 1)
        let lateCompletion = presenter.pending.values.first
        managedBridge.endManagedHTMLAppSession()
        lateCompletion?(.always)

        wait(for: [completed], timeout: 1)
        XCTAssertEqual(completionCount, 1)
        XCTAssertTrue(presenter.pending.isEmpty)
    }

    func testEndingManagedPWASessionClearsOnlySessionGrantForCurrentOrigin() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let manifest = try registerClipboardManifest(in: registry)
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let origin = "https://bridge.example.com"
        ledger.grant(appID: manifest.appID, origin: origin, capability: .clipboard, scope: .appSession)
        ledger.grant(appID: manifest.appID, origin: origin, capability: .camera, scope: .always)
        let managedBridge = WebJavaScriptBridge(
            trustRegistry: registry,
            permissionLedger: ledger,
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        managedBridge.configureManagedHTMLApp(
            appID: manifest.appID,
            documentURL: URL(string: manifest.startURL)
        )

        managedBridge.endManagedHTMLAppSession()

        XCTAssertNil(ledger.grant(
            for: manifest.appID,
            origin: origin,
            capability: .clipboard
        ))
        XCTAssertEqual(ledger.grant(
            for: manifest.appID,
            origin: origin,
            capability: .camera
        )?.scope, .always)
    }

    private func registerClipboardManifest(in registry: HTMLAppTrustRegistry) throws -> HTMLAppManifest {
        let manifest = HTMLAppManifest(
            appID: "com.example.bridge",
            name: "Bridge Demo",
            startURL: "https://bridge.example.com/index.html",
            allowedOrigins: ["https://bridge.example.com"],
            capabilities: [.clipboard, .camera],
            capabilitiesV2: [Self.clipboardDeclaration],
            routes: ["/index.html"],
            cache: HTMLAppCachePolicy(strategy: .networkOnly, version: "1", persistent: false)
        )
        try registry.register(manifest)
        return manifest
    }

    private static let clipboardDeclaration = HTMLAppActionDeclaration(
        action: .clipboard,
        origins: ["https://bridge.example.com"],
        purposeId: "bridge-clipboard",
        purpose: "Read and write clipboard values for the demo",
        scope: .always
    )
}

import WebKit
