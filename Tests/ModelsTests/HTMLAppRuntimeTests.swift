//
//  HTMLAppRuntimeTests.swift
//  WebBridgeKitTests
//

import XCTest
@testable import WebBridgeKit

final class HTMLAppRuntimeTests: XCTestCase {

    private final class MemoryStorage: HTMLAppRuntimeStorage {
        private var values: [String: Data] = [:]

        func data(forKey key: String) -> Data? {
            values[key]
        }

        func set(_ data: Data?, forKey key: String) {
            values[key] = data
        }
    }

    private final class NativeAuthorizationProvider: HTMLAppNativeAuthorizationProviding {
        var status: HTMLAppCapabilityResult.Status = .granted
        var promptResult: HTMLAppCapabilityResult.Status = .granted
        private(set) var promptedCapabilities: [HTMLAppCapability] = []

        func authorizationStatus(for capability: HTMLAppCapability) -> HTMLAppCapabilityResult.Status {
            status
        }

        func requestAuthorization(
            for capability: HTMLAppCapability,
            completion: @escaping (HTMLAppCapabilityResult.Status) -> Void
        ) {
            promptedCapabilities.append(capability)
            completion(promptResult)
        }
    }

    private let subject = HTMLAppPermissionSubject(
        gatewayIdentity: "gateway#key-1",
        appID: "com.example.inventory",
        origin: "https://inventory.example.com"
    )

    private func makeManifest(signature: HTMLAppManifestSignature? = nil) -> HTMLAppManifest {
        HTMLAppManifest(
            appID: "com.example.inventory",
            name: "Inventory",
            startURL: "https://inventory.example.com/index.html",
            allowedOrigins: ["https://inventory.example.com"],
            capabilities: [.camera],
            capabilitiesV2: [
                HTMLAppActionDeclaration(
                    action: .sensors, origins: [subject.origin], purposeId: "movement",
                    purpose: "Measure movement", scope: .always
                )
            ],
            routes: ["/"],
            cache: HTMLAppCachePolicy(strategy: .manifest, version: "1", persistent: true),
            signature: signature
        )
    }

    private func makeRequest(scope: HTMLAppPermissionScope = .always) -> HTMLAppCapabilityRequest {
        HTMLAppCapabilityRequest(
            id: "motion-request-1",
            capability: .motion,
            reason: "Measure movement",
            scope: scope,
            purposeId: "movement"
        )
    }

    private func makeGateway(
        storage: HTMLAppRuntimeStorage = MemoryStorage(),
        nativeProvider: NativeAuthorizationProvider = NativeAuthorizationProvider()
    ) throws -> (HTMLAppCapabilityGateway, NativeAuthorizationProvider) {
        let registry = HTMLAppTrustRegistry(storage: MemoryStorage())
        try registry.register(makeManifest())
        let ledger = HTMLAppPermissionLedger(storage: storage)
        let gateway = HTMLAppCapabilityGateway(
            trustRegistry: registry,
            permissionLedger: ledger,
            nativeAuthorizationProvider: nativeProvider
        )
        return (gateway, nativeProvider)
    }

    func testTrustRegistryRequiresVerifiedSignatureForManagedApps() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppTrustRegistry(storage: storage)
        let unsigned = makeManifest()
        let signed = makeManifest(signature: HTMLAppManifestSignature(
            algorithm: "ed25519",
            keyID: "inventory-key",
            value: "approved-signature"
        ))

        XCTAssertThrowsError(try registry.register(unsigned, trustPolicy: .managed { _ in true }))
        try registry.register(signed, trustPolicy: .managed { $0.signature?.value == "approved-signature" })

        XCTAssertEqual(registry.manifest(for: signed.appID), signed)
        XCTAssertEqual(HTMLAppTrustRegistry(storage: storage).manifest(for: signed.appID), signed)
    }

    func testPermissionLedgerPersistsAlwaysAndCanRevoke() {
        let storage = MemoryStorage()
        let ledger = HTMLAppPermissionLedger(storage: storage)

        ledger.grant(subject: subject, capability: .camera, scope: .always)
        XCTAssertEqual(
            HTMLAppPermissionLedger(storage: storage).grant(for: subject, capability: .camera)?.scope,
            .always
        )

        ledger.revoke(subject: subject, capability: .camera)
        XCTAssertNil(ledger.grant(for: subject, capability: .camera))
        XCTAssertNil(HTMLAppPermissionLedger(storage: storage).grant(for: subject, capability: .camera))
    }

    /// 回归 2026-08-23：网页授权管理页只知道 (appID, origin, capability)，
    /// revoke(appID:origin:capability:) 曾硬编码 "test-gateway" 拼 key，
    /// 对 local-trust / 真实网关身份写入的授权静默无效。
    func testConvenienceRevokeRemovesGrantsAcrossGatewayIdentities() {
        let storage = MemoryStorage()
        let ledger = HTMLAppPermissionLedger(storage: storage)

        let localTrust = HTMLAppPermissionSubject(
            gatewayIdentity: "local-trust",
            appID: "local.https://demo.example.com",
            origin: "https://demo.example.com"
        )
        let managed = HTMLAppPermissionSubject(
            gatewayIdentity: "gateway#key-1",
            appID: "com.example.inventory",
            origin: "https://inventory.example.com"
        )
        ledger.grant(subject: localTrust, capability: .clipboard, scope: .always)
        ledger.grant(subject: managed, capability: .clipboard, scope: .always)

        ledger.revoke(
            appID: localTrust.appID,
            origin: localTrust.origin,
            capability: .clipboard
        )

        XCTAssertNil(ledger.grant(for: localTrust, capability: .clipboard))
        XCTAssertNotNil(ledger.grant(for: managed, capability: .clipboard))

        ledger.revoke(
            appID: managed.appID,
            origin: managed.origin,
            capability: .clipboard
        )
        XCTAssertNil(ledger.grant(for: managed, capability: .clipboard))
        XCTAssertTrue(ledger.allGrants().isEmpty)
    }

    func testBrandedConsentComesFirstAndSystemPromptRunsOnlyAfterAcceptance() throws {
        let nativeProvider = NativeAuthorizationProvider()
        // First-time system state: iOS has not been asked yet.
        nativeProvider.status = .notDetermined
        let (gateway, _) = try makeGateway(nativeProvider: nativeProvider)
        let request = makeRequest()
        let documentURL = URL(string: "https://inventory.example.com/index.html")!

        let firstPass = gateway.requestAuthorization(subject: subject, documentURL: documentURL, request: request)
        XCTAssertEqual(firstPass.status, .notDetermined)
        XCTAssertEqual(firstPass.authorizationLayer, .htmlApp)
        XCTAssertTrue(nativeProvider.promptedCapabilities.isEmpty)

        let consentExpectation = expectation(description: "consent resolves")
        gateway.resolveUserConsent(
            subject: subject,
            documentURL: documentURL,
            request: request,
            approvedScope: .always,
            granted: true
        ) { result in
            defer { consentExpectation.fulfill() }
            XCTAssertEqual(result.status, .granted)
            XCTAssertEqual(result.scope, .always)
        }
        waitForExpectations(timeout: 1)

        // The system layer was only consulted after the panel was accepted.
        XCTAssertEqual(nativeProvider.promptedCapabilities, [.motion])

        let secondPass = gateway.requestAuthorization(subject: subject, documentURL: documentURL, request: request)
        XCTAssertEqual(secondPass.status, .granted)
        XCTAssertEqual(secondPass.scope, .always)
    }

    func testSystemDeniedSkipsBrandedPanelAndRequiresSettings() throws {
        let nativeProvider = NativeAuthorizationProvider()
        nativeProvider.status = .denied
        let (gateway, _) = try makeGateway(nativeProvider: nativeProvider)
        let request = makeRequest()

        let result = gateway.requestAuthorization(
            subject: subject,
            documentURL: URL(string: "https://inventory.example.com/index.html")!,
            request: request
        )

        XCTAssertEqual(result.status, .requiresSettings)
        XCTAssertEqual(result.failureReason, .systemDenied)
        XCTAssertEqual(result.authorizationLayer, .nativeSystem)
        XCTAssertTrue(nativeProvider.promptedCapabilities.isEmpty)
    }

    func testSystemRefusalAfterConsentDoesNotRecordGrant() throws {
        let nativeProvider = NativeAuthorizationProvider()
        nativeProvider.status = .notDetermined
        nativeProvider.promptResult = .denied
        let (gateway, _) = try makeGateway(nativeProvider: nativeProvider)
        let request = makeRequest()
        let documentURL = URL(string: "https://inventory.example.com/index.html")!

        _ = gateway.requestAuthorization(subject: subject, documentURL: documentURL, request: request)

        let refusalExpectation = expectation(description: "consent resolves with system refusal")
        gateway.resolveUserConsent(
            subject: subject,
            documentURL: documentURL,
            request: request,
            approvedScope: .always,
            granted: true
        ) { result in
            defer { refusalExpectation.fulfill() }
            XCTAssertEqual(result.status, .requiresSettings)
            XCTAssertEqual(result.failureReason, .systemDenied)
        }
        waitForExpectations(timeout: 1)

        XCTAssertNil(gateway.permissionLedger.grant(for: subject, capability: .motion, actionIdentity: "movement"))
    }

    func testGatewayRejectsUntrustedOriginAndRevocationRestoresPrompt() throws {
        let (gateway, _) = try makeGateway()
        let request = makeRequest()
        let trustedURL = URL(string: "https://inventory.example.com/index.html")!

        XCTAssertEqual(
            gateway.requestAuthorization(
                subject: subject,
                documentURL: URL(string: "https://attacker.example.com/index.html")!,
                request: request
            ).failureReason,
            .originMismatch
        )

        _ = gateway.requestAuthorization(subject: subject, documentURL: trustedURL, request: request)
        let consentExpectation = expectation(description: "consent granted")
        gateway.resolveUserConsent(
            subject: subject,
            documentURL: trustedURL,
            request: request,
            approvedScope: .always,
            granted: true
        ) { _ in consentExpectation.fulfill() }
        waitForExpectations(timeout: 1)

        gateway.revokeAuthorization(subject: subject, capability: .motion)

        let afterRevoke = gateway.requestAuthorization(subject: subject, documentURL: trustedURL, request: request)
        XCTAssertEqual(afterRevoke.status, .notDetermined)
        XCTAssertEqual(afterRevoke.authorizationLayer, .htmlApp)
    }

    func testLegacyCameraDoesNotOpenABrandedConsentPanel() throws {
        let (gateway, provider) = try makeGateway()
        let document = try XCTUnwrap(URL(string: "https://inventory.example.com/index.html"))
        let request = HTMLAppCapabilityRequest(
            id: "camera-legacy", capability: .camera, reason: "Scan a barcode", scope: .always
        )
        let result = gateway.requestAuthorization(subject: subject, documentURL: document, request: request)
        XCTAssertEqual(result.status, .denied)
        XCTAssertEqual(result.failureReason, .undeclaredCapability)
        XCTAssertTrue(provider.promptedCapabilities.isEmpty)
    }

    func testUnregisteredAppAndUndeclaredCapabilityHaveStableReasons() throws {
        let (gateway, _) = try makeGateway()
        let unknownSubject = HTMLAppPermissionSubject(
            gatewayIdentity: subject.gatewayIdentity,
            appID: "com.example.missing",
            origin: subject.origin
        )

        let unregistered = gateway.requestAuthorization(
            subject: unknownSubject,
            documentURL: URL(string: "https://inventory.example.com/index.html")!,
            request: makeRequest()
        )
        XCTAssertEqual(unregistered.failureReason, .appNotRegistered)

        let undeclaredRequest = HTMLAppCapabilityRequest(
            id: "location-request",
            capability: .location,
            reason: "Where am I",
            scope: .once
        )
        let undeclared = gateway.requestAuthorization(
            subject: subject,
            documentURL: URL(string: "https://inventory.example.com/index.html")!,
            request: undeclaredRequest
        )
        XCTAssertEqual(undeclared.failureReason, .undeclaredCapability)
    }

    func testGatewayCancellationConsumesOnlyTheMatchingPendingRequest() throws {
        let registry = HTMLAppTrustRegistry(storage: MemoryStorage())
        let manifest = makeManifest()
        try registry.register(manifest)
        let gateway = HTMLAppCapabilityGateway(
            trustRegistry: registry,
            permissionLedger: HTMLAppPermissionLedger(storage: MemoryStorage()),
            nativeAuthorizationProvider: NativeAuthorizationProvider()
        )
        let request = makeRequest(scope: .always)
        let documentURL = try XCTUnwrap(URL(string: manifest.startURL))
        let subject = HTMLAppPermissionSubject(
            gatewayIdentity: "test-gateway",
            appID: manifest.appID,
            origin: try XCTUnwrap(HTMLAppOrigin.canonicalOrigin(forDocumentURL: documentURL))
        )

        XCTAssertEqual(
            gateway.requestAuthorization(subject: subject, documentURL: documentURL, request: request).status,
            .notDetermined
        )
        gateway.cancelPendingRequests(subject: subject)
        let completion = expectation(description: "cancelled request")
        gateway.resolveUserConsent(
            subject: subject,
            documentURL: documentURL,
            request: request,
            approvedScope: .always,
            granted: true
        ) { result in
            XCTAssertEqual(result.status, .denied)
            completion.fulfill()
        }
        wait(for: [completion], timeout: 1)
    }

    func testBridgeCapabilityPolicyMapsProtectedActionsAndDynamicFileOperations() {
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(for: "camera", body: [:]), .camera)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(for: "scan", body: [:]), .scan)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(
            for: "file",
            body: [:]
        ), .fileImport)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(
            for: "media",
            body: ["params": ["action": "saveFile"]]
        ), .fileExport)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(
            for: "systemExtra",
            body: ["params": ["action": "authenticate"]]
        ), .biometrics)
        XCTAssertEqual(HTMLAppBridgeCapabilityPolicy.capability(for: "sensors", body: [:]), .motion)
        // 纯容器交互（2026-08-22 产品决策）：gesture/layout/screen/mirroring
        // 只读或纯展示，不涉用户隐私，免授权。
        XCTAssertNil(HTMLAppBridgeCapabilityPolicy.capability(for: "screen", body: [:]))
        XCTAssertNil(HTMLAppBridgeCapabilityPolicy.capability(for: "gesture", body: [:]))
        XCTAssertNil(HTMLAppBridgeCapabilityPolicy.capability(for: "layout", body: [:]))
        XCTAssertNil(HTMLAppBridgeCapabilityPolicy.capability(for: "mirroring", body: [:]))
        XCTAssertNil(HTMLAppBridgeCapabilityPolicy.capability(for: "getSystemInfo", body: [:]))
    }
}

/// 页面 meta 声明身份（Layer 2.5）：解析、命名空间、能力清单门
final class HTMLAppDeclaredIdentityTests: XCTestCase {
    func testParseValidIdentityWithNameAndCapabilities() {
        let identity = HTMLAppDeclaredIdentity.parse(
            appID: "com.example.inventory",
            appName: "  库存工具  ",
            capabilities: "clipboard, camera ,bluetooth"
        )
        XCTAssertNotNil(identity)
        XCTAssertEqual(identity?.appID, "com.example.inventory")
        XCTAssertEqual(identity?.appName, "库存工具")
        XCTAssertEqual(identity?.capabilities, [.clipboard, .camera, .bluetooth])
        XCTAssertEqual(identity?.namespacedAppID, "page.com.example.inventory")
    }

    func testInvalidOrMissingAppIDFallsBackToNil() {
        XCTAssertNil(HTMLAppDeclaredIdentity.parse(appID: nil, appName: nil, capabilities: nil))
        XCTAssertNil(HTMLAppDeclaredIdentity.parse(appID: "", appName: nil, capabilities: nil))
        XCTAssertNil(HTMLAppDeclaredIdentity.parse(appID: "  ", appName: nil, capabilities: nil))
        // 非法字符（空格/斜杠/冒号）直接判无效——不做修复，防止拼错 ID 悄悄换身份
        XCTAssertNil(HTMLAppDeclaredIdentity.parse(appID: "com example/x", appName: nil, capabilities: nil))
        // 超长
        XCTAssertNil(HTMLAppDeclaredIdentity.parse(appID: String(repeating: "a", count: 65), appName: nil, capabilities: nil))
    }

    func testEmptyCapabilityListMeansUnconstrained() {
        let identity = HTMLAppDeclaredIdentity.parse(appID: "com.example.a", appName: nil, capabilities: nil)
        XCTAssertEqual(identity?.capabilities, [])
    }

    func testExtractionResultParsing() {
        let json = "{\"id\":\"com.example.b\",\"name\":\"B\",\"caps\":\"clipboard\"}"
        let identity = HTMLAppDeclaredIdentity.parse(extractionResult: json)
        XCTAssertEqual(identity?.namespacedAppID, "page.com.example.b")
        XCTAssertEqual(identity?.appName, "B")

        XCTAssertNil(HTMLAppDeclaredIdentity.parse(extractionResult: nil))
        XCTAssertNil(HTMLAppDeclaredIdentity.parse(extractionResult: 42))
        XCTAssertNil(HTMLAppDeclaredIdentity.parse(extractionResult: "{\"id\":null,\"name\":null,\"caps\":null}"))
    }
}
